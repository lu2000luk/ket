defmodule Ket.Scripts.JourneyNode do
  @moduledoc """
  The definition a script gives `journeys.node(slug, def)` (05 §11.1.1, 03 §7 `JourneyNodeDef`, R-28): JS passes it
  to the shim, which stores it as the hook's `node` option; Elixir declares it in `hooks/0` as
  `{"journeys.node:<slug>", node: %{...}}`. `normalize/1` checks it and fills the defaults, `Ket.Scripts.Manifest`
  stores the normalized form, the registry handler carries it (`node`), and `Ket.Messaging.Journeys` reads it for
  the palette, publish checks and runs.

  Fields (camelCase, as in JS): `name` (required, ≤ 80), `icon` (default `puzzle`), `description`, `input` (a JSON
  Schema object of the settings, `Ket.Flags.Schema` subset, top-level field types string, number, integer,
  boolean, object, array, or an `enum`), `outputs` (1..20 unique port names, default `["next"]`; `error` is the
  error port), `output` (JSON Schema of the result's `data`, default any object), `execution` (`durable` default,
  or `sync`), `timeoutMs` (sync 1..30 000, default 5 000; durable 1..900 000, default 30 000), `maxAttempts`
  (durable 1..20, default 3; sync is always 1). `schema_hash/1` is the sha256 of `input`, `output` and `outputs`.
  """
  alias Ket.Flags.Schema

  @port ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @field_types ~w(string number integer boolean object array)
  @fields ~w(name icon description input outputs output execution timeoutMs maxAttempts)
  @limits %{"sync" => {5_000, 30_000}, "durable" => {30_000, 900_000}}

  @doc "Execution modes."
  def executions, do: Map.keys(@limits)

  @doc "Checks a definition and fills its defaults: `{:ok, def}` or `{:error, message}`."
  @spec normalize(term()) :: {:ok, map()} | {:error, String.t()}
  def normalize(%{} = d) do
    d = Map.new(d, fn {k, v} -> {to_string(k), v} end)
    execution = d["execution"] || "durable"

    with :ok <- known(d),
         :ok <- name(d["name"]),
         :ok <- optional_string(d, "icon", 64),
         :ok <- optional_string(d, "description", 1_000),
         {:ok, input} <- input(d["input"]),
         {:ok, outputs} <- outputs(d["outputs"]),
         {:ok, output} <- output(d["output"]),
         {:ok, {default_ms, max_ms}} <- execution(execution),
         {:ok, timeout} <- int(d["timeoutMs"], default_ms, 1..max_ms, "timeoutMs"),
         {:ok, attempts} <- attempts(execution, d["maxAttempts"]) do
      {:ok,
       %{
         "name" => d["name"],
         "icon" => d["icon"] || "puzzle",
         "description" => d["description"],
         "input" => input,
         "outputs" => outputs,
         "output" => output,
         "execution" => execution,
         "timeoutMs" => timeout,
         "maxAttempts" => attempts
       }}
    end
  end

  def normalize(_), do: {:error, "the node definition must be an object"}

  @doc "sha256 (hex) of the definition's `input`, `output` and `outputs`: what a published journey pins."
  @spec schema_hash(map()) :: String.t()
  def schema_hash(d) do
    [d["input"], d["output"], d["outputs"]]
    |> canon()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canon(%{} = m),
    do: Jason.OrderedObject.new(m |> Enum.sort() |> Enum.map(fn {k, v} -> {k, canon(v)} end))

  defp canon(l) when is_list(l), do: Enum.map(l, &canon/1)
  defp canon(v), do: v

  defp known(d) do
    case Map.keys(d) -- @fields do
      [] -> :ok
      [k | _] -> {:error, "unknown node definition field #{k}"}
    end
  end

  defp name(n) when is_binary(n) and n != "" and byte_size(n) <= 80, do: :ok
  defp name(_), do: {:error, "name is required (at most 80 bytes)"}

  defp optional_string(d, k, max) do
    case d[k] do
      nil -> :ok
      s when is_binary(s) and byte_size(s) <= max -> :ok
      _ -> {:error, "#{k} must be a string of at most #{max} bytes"}
    end
  end

  defp input(nil), do: {:ok, %{"type" => "object", "properties" => %{}}}

  defp input(%{"type" => "object"} = s) do
    with :ok <- schema(s, "input"),
         :ok <- field_types(s["properties"] || %{}) do
      {:ok, s}
    end
  end

  defp input(_), do: {:error, "input must be a JSON Schema with type object"}

  defp field_types(%{} = props) do
    case Enum.find(props, fn {_, f} -> not field?(f) end) do
      nil ->
        :ok

      {k, _} ->
        {:error,
         "input.#{k}: a field is a string, number, integer, boolean, enum, object or array"}
    end
  end

  defp field_types(_), do: {:error, "input.properties must be an object"}

  defp field?(%{"enum" => [_ | _]}), do: true
  defp field?(%{"type" => t}) when t in @field_types, do: true
  defp field?(_), do: false

  defp outputs(nil), do: {:ok, ["next"]}

  defp outputs(l) when is_list(l) and length(l) in 1..20 do
    cond do
      not Enum.all?(l, &(is_binary(&1) and Regex.match?(@port, &1))) ->
        {:error, "outputs: port names are letters, digits, _ and -, up to 64"}

      length(Enum.uniq(l)) != length(l) ->
        {:error, "outputs: port names must be unique"}

      true ->
        {:ok, l}
    end
  end

  defp outputs(_), do: {:error, "outputs must list 1..20 port names"}

  defp output(nil), do: {:ok, nil}

  defp output(%{} = s) do
    if s["type"] in [nil, "object"],
      do: with(:ok <- schema(s, "output"), do: {:ok, s}),
      else: {:error, "output must be a JSON Schema of an object"}
  end

  defp output(_), do: {:error, "output must be a JSON Schema of an object"}

  defp schema(s, field) do
    case Schema.check(s) do
      :ok -> :ok
      {:error, {path, msg}} -> {:error, "#{field}#{path}: #{msg}"}
    end
  end

  defp execution(e) do
    case @limits[e] do
      nil -> {:error, "execution is sync or durable"}
      limits -> {:ok, limits}
    end
  end

  defp attempts("sync", nil), do: {:ok, 1}
  defp attempts("sync", 1), do: {:ok, 1}

  defp attempts("sync", _),
    do: {:error, "maxAttempts is for durable nodes (sync nodes never retry)"}

  defp attempts("durable", n), do: int(n, 3, 1..20, "maxAttempts")

  defp int(nil, default, _range, _k), do: {:ok, default}
  defp int(n, _default, a..b//_, _k) when is_integer(n) and n >= a and n <= b, do: {:ok, n}
  defp int(_, _default, a..b//_, k), do: {:error, "#{k} must be #{a}..#{b}"}
end
