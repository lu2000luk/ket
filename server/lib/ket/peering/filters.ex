defmodule Ket.Peering.Filters do
  @moduledoc """
  Row filters of shares and pushes (21 §8.1): one KEX expression per data kind over the row. Every kind stored in an
  analytics table reads its columns as `row.<column>` (typed from `Ket.Analytics.Schema`; a JSON or map column as
  `row.<column>.<key>`); `events` also has `event.name`, `props.<key>`, and traces, logs and metrics have
  `attrs.<key>` and `resource.<key>`, as the forward rules do. This module checks and names them;
  `Ket.Peering.FilterSQL` turns them into SQL, which `Ket.Peering.Scopes` puts into the backend's row policies.
  Other Ops do not apply them, so `Ket.Ops.PeerGate` refuses an Op that reads a filtered kind.
  """
  alias Ket.Analytics.Schema
  alias Ket.Flags.{Expr, KIR}

  @tables %{
    "events" => "events",
    "users" => "users",
    "sessions" => "sessions",
    "traces" => "otel_spans",
    "logs" => "otel_logs",
    "metrics" => "otel_metrics",
    "request_traces" => "request_traces",
    "ai_requests" => "ai_requests",
    "crashes" => "crash_occurrences",
    "feedback" => "feedback"
  }

  # what an Op of a derived kind reads besides its own rows: a filter on them restricts it too
  @reads %{
    "insights" => ~w(events users sessions),
    "cohorts" => ~w(events users),
    "computed" => ~w(events users)
  }

  @attrs %{"attrs.*" => :dyn, "resource.*" => :dyn}
  @extra %{
    "events" => %{"event.name" => :string, "props.*" => :dyn},
    "traces" => @attrs,
    "logs" => @attrs,
    "metrics" => @attrs
  }
  @alert %{"alert.name" => :string, "alert.severity" => :string, "alert.labels.*" => :dyn}

  @doc "The analytics table of each data kind that has rows."
  @spec tables() :: %{String.t() => String.t()}
  def tables, do: @tables

  @doc "`kinds` plus the kinds their data is derived from."
  @spec closure([String.t()]) :: [String.t()]
  def closure(kinds), do: Enum.uniq(kinds ++ Enum.flat_map(kinds, &Map.get(@reads, &1, [])))

  @doc "The variables a filter of `kind` may read (`Ket.Flags.Expr` `vars:`), or nil when the kind takes none."
  @spec variables(String.t()) :: %{String.t() => atom} | nil
  def variables("alerts"), do: @alert

  def variables(kind) do
    with table when is_binary(table) <- @tables[kind] do
      for c <- Schema.table(table).columns, {k, t} <- var(c), into: Map.get(@extra, kind, %{}) do
        {k, t}
      end
    end
  end

  # env_id is the share's own scope, never a filter
  defp var(%{name: "env_id"}), do: []

  defp var(%{name: name, type: type}) do
    type = type |> String.replace(~r/\A(?:Nullable|LowCardinality)\(/, "") |> unwrap()

    cond do
      type =~ ~r/\A(?:Map|JSON|Tuple)/ -> [{"row.#{name}.*", :dyn}]
      type =~ ~r/\A(?:U?Int|Float|Decimal)/ -> [{"row.#{name}", :number}]
      type =~ ~r/\ABool/ -> [{"row.#{name}", :bool}]
      type =~ ~r/\A(?:String|FixedString|Enum|UUID)/ -> [{"row.#{name}", :string}]
      true -> [{"row.#{name}", :dyn}]
    end
  end

  defp unwrap("Nullable(" <> t), do: t
  defp unwrap(t), do: t

  @doc "Compiles `src` for `kind`: `{:ok, compiled}` or a message with the position."
  @spec compile(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def compile(kind, src) do
    case variables(kind) do
      nil ->
        {:error,
         "takes no row filter (kinds with rows: #{@tables |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"}

      vars ->
        case Expr.compile(src, vars: vars) do
          {:ok, %{locality: :server}} -> {:error, "cannot use cohorts or other server lookups"}
          {:error, e} -> {:error, "line #{e.line}, column #{e.col}: #{e.message}"}
          ok -> ok
        end
    end
  end

  # --- outside the database: pushed rows -----------------------------------------------------------------------------

  # roots whose keys may hold dots
  @maps ~w(attrs resource props)

  @doc """
  A push filter ready for `passes?/2`. nil or empty matches everything; one that no longer compiles (a language
  change) matches nothing.
  """
  @spec load(String.t(), String.t() | nil) :: term()
  def load(_kind, src) when src in [nil, ""], do: true

  def load(kind, src) do
    with {:ok, c} <- compile(kind, src),
         {:ok, kir} <- KIR.load(flat(c.kir), %{"regex" => c.regex}) do
      kir
    else
      _ -> false
    end
  end

  @doc "Whether the row with `vars` (`variables/1`, string keys) passes a loaded filter."
  @spec passes?(term(), map()) :: boolean()
  def passes?(loaded, _vars) when is_boolean(loaded), do: loaded
  def passes?(kir, vars), do: KIR.Eval.eval_condition(kir, vars, unit: "") == {:ok, true}

  defp flat([op, path]) when op in ["v", "has"] do
    case if(is_binary(path), do: String.split(path, "."), else: path) do
      [root, _ | _] = segs when root in @maps ->
        [op, [root, segs |> tl() |> Enum.join(".")]]

      ["alert", "labels", _ | _] = segs ->
        [op, ["alert", "labels", segs |> Enum.drop(2) |> Enum.join(".")]]

      ["row", col, _ | _] = segs ->
        [op, ["row", col, segs |> Enum.drop(2) |> Enum.join(".")]]

      _ ->
        [op, path]
    end
  end

  defp flat(l) when is_list(l), do: Enum.map(l, &flat/1)
  defp flat(v), do: v

  @doc "The attribute map `m` with its nested maps also under their dotted keys."
  @spec dotted(map()) :: map()
  def dotted(m) do
    Enum.reduce(m, m, fn
      {k, %{} = v}, acc ->
        v |> dotted() |> Map.new(fn {j, x} -> {k <> "." <> j, x} end) |> Map.merge(acc)

      _, acc ->
        acc
    end)
  end
end
