defmodule Ket.Insights.Dashboards.Action do
  @moduledoc """
  The `action` of a dashboard action tile (08 §2.5 "Action tiles"): a button that runs a deployed script's job
  (`jobs.run:<job>` of script `script`) with the values of a small form as the job's args.

      %{"script" => "billing", "job" => "refund", "label" => "Refund", "icon" => "undo-2",
        "style" => "default" | "outline" | "destructive", "confirm" => true | false (nil: the env's default),
        "params" => [%{"name" => "order_id", "label" => "Order", "type" => "text", "required" => true,
                       "default" => "", "options" => ["a", "b"]}]}

  Param types: text, number, boolean, select (one of `options`), date (`YYYY-MM-DD`), user (a user id or
  distinct id), json (any JSON value).
  """
  alias Ket.Error

  @keys ~w(script job label icon style confirm params)
  @param_keys ~w(name label type required default options)
  @types ~w(text number boolean select date user json)
  @styles ~w(default outline destructive)
  @max_params 20
  @max_options 100
  @max_value 16_384

  @doc "Checks an action tile's `action` object."
  @spec check(term()) :: :ok | {:error, Error.t()}
  def check(%{} = a) do
    cond do
      map_size(Map.drop(a, @keys)) > 0 ->
        bad("an action takes #{Enum.join(@keys, ", ")}")

      not (is_binary(a["script"]) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/, a["script"])) ->
        bad("action script is a script slug")

      not (is_binary(a["job"]) and Regex.match?(~r/\A[A-Za-z0-9_.-]{1,100}\z/, a["job"])) ->
        bad("action job is the name of the script's jobs.run:<job> handler")

      not text?(a["label"], 60) or not text?(a["icon"], 40) ->
        bad("action label is at most 60 characters and icon at most 40")

      a["style"] not in [nil | @styles] ->
        bad("action style is one of #{Enum.join(@styles, ", ")}")

      a["confirm"] not in [nil, true, false] ->
        bad("action confirm is a boolean")

      true ->
        params(Map.get(a, "params", []))
    end
  end

  def check(_), do: bad("an action tile has an action object")

  defp params(ps) when is_list(ps) and length(ps) <= @max_params do
    names = Enum.map(ps, &(is_map(&1) && &1["name"]))

    if length(Enum.uniq(names)) == length(names),
      do: Enum.find_value(ps, :ok, &param/1),
      else: bad("action param names are unique")
  end

  defp params(_), do: bad("action params is a list of at most #{@max_params}")

  defp param(%{} = p) do
    cond do
      map_size(Map.drop(p, @param_keys)) > 0 ->
        bad("an action param takes #{Enum.join(@param_keys, ", ")}")

      not (is_binary(p["name"]) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, p["name"])) ->
        bad("an action param name is an identifier")

      p["type"] not in @types ->
        bad("action param #{p["name"]}: type is one of #{Enum.join(@types, ", ")}")

      not text?(p["label"], 100) or p["required"] not in [nil, true, false] ->
        bad("action param #{p["name"]}: label is at most 100 characters, required a boolean")

      p["type"] == "select" and not options?(p["options"]) ->
        bad("action param #{p["name"]}: a select has 1..#{@max_options} string options")

      p["type"] != "select" and Map.has_key?(p, "options") ->
        bad("action param #{p["name"]}: only a select has options")

      byte_size(Jason.encode!(Map.get(p, "default"))) > @max_value ->
        bad("action param #{p["name"]}: the default is at most #{@max_value} bytes")

      Map.get(p, "default") not in [nil, ""] and match?({:error, _}, value(p, p["default"])) ->
        bad("action param #{p["name"]}: the default is not a valid #{p["type"]}")

      true ->
        nil
    end
  end

  defp param(_), do: bad("an action param is an object")

  @doc """
  The job args of a run: each declared param from `values` (by name), else its default; a required param with no
  value, a value of the wrong type and a name that is not declared are `invalid_input`.
  """
  @spec args(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def args(action, values) when is_map(values) do
    ps = Map.get(action, "params", [])
    unknown = Map.keys(values) -- Enum.map(ps, & &1["name"])

    if unknown != [] do
      bad("unknown params: #{Enum.join(unknown, ", ")}")
    else
      Enum.reduce_while(ps, {:ok, %{}}, fn p, {:ok, acc} ->
        v = Map.get(values, p["name"], Map.get(p, "default"))

        cond do
          not blank?(v, p) -> run_value(p, v, acc)
          p["required"] == true -> {:halt, bad("#{label(p)} is required")}
          true -> {:cont, {:ok, acc}}
        end
      end)
    end
  end

  def args(_action, _values), do: bad("params is an object")

  defp run_value(p, v, acc) do
    case value(p, v) do
      {:ok, v} -> {:cont, {:ok, Map.put(acc, p["name"], v)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp blank?(v, %{"type" => "boolean"}), do: v == nil
  defp blank?(v, %{"type" => "json"}), do: v == nil
  defp blank?(v, _p), do: v in [nil, ""]

  defp value(%{"type" => t}, v) when t in ["text", "user"] and is_binary(v),
    do:
      if(String.length(v) <= 4000,
        do: {:ok, v},
        else: bad("a text value is at most 4000 characters")
      )

  defp value(%{"type" => "number"}, v) when is_number(v), do: {:ok, v}

  defp value(%{"type" => "number"} = p, v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {f, ""} -> {:ok, if(f == Float.round(f) and abs(f) < 1.0e15, do: trunc(f), else: f)}
      _ -> bad("#{label(p)} is a number")
    end
  end

  defp value(%{"type" => "boolean"}, v) when is_boolean(v), do: {:ok, v}

  defp value(%{"type" => "select"} = p, v) when is_binary(v),
    do: if(v in p["options"], do: {:ok, v}, else: bad("#{label(p)} is one of its options"))

  defp value(%{"type" => "date"} = p, v) when is_binary(v) do
    case Date.from_iso8601(v) do
      {:ok, _} -> {:ok, v}
      _ -> bad("#{label(p)} is a date (YYYY-MM-DD)")
    end
  end

  defp value(%{"type" => "json"} = p, v) do
    if byte_size(Jason.encode!(v)) <= @max_value,
      do: {:ok, v},
      else: bad("#{label(p)} is at most #{@max_value} bytes of JSON")
  end

  defp value(p, _v), do: bad("#{label(p)} is a #{p["type"]}")

  defp label(p), do: p["label"] || p["name"]

  defp options?(os),
    do:
      is_list(os) and length(os) in 1..@max_options and
        Enum.all?(os, &(is_binary(&1) and String.length(&1) in 1..200))

  defp text?(nil, _max), do: true
  defp text?(s, max), do: is_binary(s) and String.length(s) <= max

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
