defmodule Ket.Peering.Filters do
  @moduledoc """
  Row filters of shares and pushes (21 §8.1): one KEX expression per data kind over the row. Every kind stored in an
  analytics table reads its columns as `row.<column>` (typed from `Ket.Analytics.Schema`; a JSON or map column as
  `row.<column>.<key>`); `events` also has `event.name`, `props.<key>`. This module checks and names them; the
  backend row policies that apply them come with `peering.query` (#412), and until then `Ket.Ops.PeerGate` refuses
  an Op that reads a filtered kind.
  """
  alias Ket.Analytics.Schema
  alias Ket.Flags.Expr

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

  @extra %{"events" => %{"event.name" => :string, "props.*" => :dyn}}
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
        with {:error, e} <- Expr.compile(src, vars: vars),
             do: {:error, "line #{e.line}, column #{e.col}: #{e.message}"}
    end
  end
end
