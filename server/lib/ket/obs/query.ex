defmodule Ket.Obs.Query do
  @moduledoc """
  Normalized observability queries (21 §3.2): one struct per shape, built and checked by `new/2` from a JSON-shaped
  map (string or atom keys). Times are unix milliseconds; a query without `from_ms` / `to_ms` reads the last hour.

  | Shape | Struct | Result (what a kind's `query/3` answers) |
  |---|---|---|
  | `trace_get` | `TraceGet` | `%{"spans" => [span]}` |
  | `trace_search` | `TraceSearch` | `%{"traces" => [%{trace_id, root_service, root_name, start_ms, duration_ms, span_count, error_count}]}` |
  | `log_search` | `LogSearch` | `%{"logs" => [%{time_ns, service, severity_number, severity_text, body, trace_id, span_id, attributes}]}` |
  | `metric_range` | `MetricRange` | `%{"series" => [%{labels, points: [[ts_ms, value]]}]}` |
  | `labels` | `Labels` | `%{"names" => [..]}`, or `%{"values" => [..]}` with `name` |

  A span is `%{trace_id, span_id, parent_span_id, name, kind, status, service, start_ns, duration_ns, attributes}`
  (ids lowercase hex, `kind` and `status` the names `Ket.Otel.Read` uses). Every result may carry
  `"partial" => true`: the kind applied a filter it cannot express natively after fetching and its page budget ran
  out (21 §3.2).

  Its own boundary (only `Ket.Error`), so `Ket.Integrations` can use it without depending on `Ket.Obs`, which
  reads `Ket.Otel` (that depends on `Ket.Integrations`).
  """
  use Boundary,
    top_level?: true,
    deps: [Ket.Error],
    exports: [TraceGet, TraceSearch, LogSearch, MetricRange, Labels]

  alias Ket.Error

  @shapes ~w(trace_get trace_search log_search metric_range labels)
  @signals ~w(traces logs metrics)
  @statuses ~w(ok error unset)
  @aggs ~w(sum avg min max count)
  @match_ops ~w(= != =~ !~)
  @max_limit 10_000
  @max_text 4096
  @hour 3_600_000

  defmodule TraceGet do
    @moduledoc "A trace by id; `from_ms` / `to_ms` are an optional hint of when it ran."
    @enforce_keys [:trace_id]
    @type t :: %__MODULE__{}
    defstruct [:trace_id, :from_ms, :to_ms]
  end

  defmodule TraceSearch do
    @moduledoc "Trace summaries in a time range."
    @type t :: %__MODULE__{}
    defstruct [
      :from_ms,
      :to_ms,
      :service,
      :span_name,
      :status,
      :min_duration_ms,
      :max_duration_ms,
      attributes: [],
      limit: 20,
      order: "latest"
    ]
  end

  defmodule LogSearch do
    @moduledoc "Log records in a time range; `direction` `backward` is newest first."
    @type t :: %__MODULE__{}
    defstruct [
      :from_ms,
      :to_ms,
      :min_severity,
      :max_severity,
      :contains,
      :regex,
      :trace_id,
      services: [],
      attributes: [],
      limit: 100,
      direction: "backward"
    ]
  end

  defmodule MetricRange do
    @moduledoc "One metric's series over a range at `step_s`; `matchers` are `{label, op, value}`."
    @enforce_keys [:name]
    @type t :: %__MODULE__{}
    defstruct [:name, :from_ms, :to_ms, :aggregation, matchers: [], by: [], step_s: 60]
  end

  defmodule Labels do
    @moduledoc "Label (attribute) names of a signal, or the values of label `name`."
    @type t :: %__MODULE__{}
    defstruct [:name, :from_ms, :to_ms, signal: "traces"]
  end

  @type t :: TraceGet.t() | TraceSearch.t() | LogSearch.t() | MetricRange.t() | Labels.t()

  @doc "The shape names."
  @spec shapes() :: [String.t()]
  def shapes, do: @shapes

  @doc "The shape name of a query struct."
  @spec shape(t()) :: String.t()
  def shape(%TraceGet{}), do: "trace_get"
  def shape(%TraceSearch{}), do: "trace_search"
  def shape(%LogSearch{}), do: "log_search"
  def shape(%MetricRange{}), do: "metric_range"
  def shape(%Labels{}), do: "labels"

  @doc "The signal a query reads."
  @spec signal(t()) :: String.t()
  def signal(%TraceGet{}), do: "traces"
  def signal(%TraceSearch{}), do: "traces"
  def signal(%LogSearch{}), do: "logs"
  def signal(%MetricRange{}), do: "metrics"
  def signal(%Labels{signal: s}), do: s

  @doc """
  Builds the query of `shape` from `params`: `{:ok, struct}` or `invalid_input` naming the field. Missing times
  default to the last hour before now (`to_ms` now, `from_ms` an hour before `to_ms`).
  """
  @spec new(String.t() | atom(), map()) :: {:ok, t()} | {:error, Error.t()}
  def new(shape, params) when is_map(params) do
    p = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    try do
      {:ok, build(to_string(shape), p)}
    catch
      {:invalid, msg} -> {:error, Error.new(:invalid_input, msg, %{reason: "invalid_query"})}
    end
  end

  def new(_shape, _params), do: {:error, Error.new(:invalid_input, "query must be an object")}

  defp build("trace_get", p) do
    {from, to} = optional_range(p)
    %TraceGet{trace_id: trace_id!(p["trace_id"], "trace_id"), from_ms: from, to_ms: to}
  end

  defp build("trace_search", p) do
    {from, to} = range(p)

    %TraceSearch{
      from_ms: from,
      to_ms: to,
      service: text(p, "service"),
      span_name: text(p, "span_name"),
      status: enum(p, "status", @statuses),
      min_duration_ms: number(p, "min_duration_ms"),
      max_duration_ms: number(p, "max_duration_ms"),
      attributes: attributes(p["attributes"]),
      limit: int(p, "limit", 1..@max_limit, 20),
      order: enum(p, "order", ~w(latest slowest)) || "latest"
    }
  end

  defp build("log_search", p) do
    {from, to} = range(p)

    %LogSearch{
      from_ms: from,
      to_ms: to,
      services: strings(p, "services"),
      min_severity: int(p, "min_severity", 0..24, nil),
      max_severity: int(p, "max_severity", 0..24, nil),
      contains: text(p, "contains"),
      regex: regex(p["regex"]),
      trace_id: p["trace_id"] && trace_id!(p["trace_id"], "trace_id"),
      attributes: attributes(p["attributes"]),
      limit: int(p, "limit", 1..@max_limit, 100),
      direction: enum(p, "direction", ~w(backward forward)) || "backward"
    }
  end

  defp build("metric_range", p) do
    {from, to} = range(p)

    %MetricRange{
      name: text(p, "name") || throw({:invalid, "name is required"}),
      from_ms: from,
      to_ms: to,
      aggregation: enum(p, "aggregation", @aggs),
      matchers: matchers(p["matchers"]),
      by: strings(p, "by"),
      step_s: int(p, "step_s", 1..86_400, 60)
    }
  end

  defp build("labels", p) do
    {from, to} = range(p)

    %Labels{
      signal: enum(p, "signal", @signals) || "traces",
      name: text(p, "name"),
      from_ms: from,
      to_ms: to
    }
  end

  defp build(shape, _p),
    do: throw({:invalid, "unknown query shape #{inspect(shape)} (#{Enum.join(@shapes, ", ")})"})

  # --- fields -------------------------------------------------------------------------------------------------------

  defp range(p) do
    to = time(p, "to_ms") || System.system_time(:millisecond)
    from = time(p, "from_ms") || to - @hour
    if from > to, do: throw({:invalid, "from_ms must not be after to_ms"})
    {from, to}
  end

  defp optional_range(p) do
    case {time(p, "from_ms"), time(p, "to_ms")} do
      {nil, nil} -> {nil, nil}
      _ -> range(p)
    end
  end

  defp time(p, key) do
    case p[key] do
      nil -> nil
      n when is_integer(n) and n >= 0 -> n
      _ -> throw({:invalid, "#{key} must be unix milliseconds"})
    end
  end

  defp trace_id!(v, key) do
    if is_binary(v) and v =~ ~r/\A[0-9a-fA-F]{1,32}\z/,
      do: v |> String.downcase() |> String.pad_leading(32, "0"),
      else: throw({:invalid, "#{key} must be a hex trace id (at most 32 digits)"})
  end

  defp text(p, key) do
    case p[key] do
      nil -> nil
      "" -> nil
      s when is_binary(s) and byte_size(s) <= @max_text -> s
      _ -> throw({:invalid, "#{key} must be a string of at most #{@max_text} bytes"})
    end
  end

  defp enum(p, key, allowed) do
    case p[key] do
      nil ->
        nil

      v ->
        if v in allowed,
          do: v,
          else: throw({:invalid, "#{key} is one of #{Enum.join(allowed, ", ")}"})
    end
  end

  defp number(p, key) do
    case p[key] do
      nil -> nil
      n when is_number(n) and n >= 0 -> n
      _ -> throw({:invalid, "#{key} must be a number >= 0"})
    end
  end

  defp int(p, key, %Range{first: lo, last: hi}, default) do
    case p[key] do
      nil -> default
      n when is_integer(n) and n >= lo and n <= hi -> n
      _ -> throw({:invalid, "#{key} must be an integer in #{lo}..#{hi}"})
    end
  end

  defp strings(p, key) do
    case p[key] do
      nil ->
        []

      l when is_list(l) and length(l) <= 100 ->
        if Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..256)),
          do: l,
          else: throw({:invalid, "#{key} must be strings of 1..256 bytes"})

      _ ->
        throw({:invalid, "#{key} must be a list of at most 100 strings"})
    end
  end

  # `{key => value}` or `[[key, value]]`, string values
  defp attributes(nil), do: []

  defp attributes(%{} = m), do: attributes(Enum.map(m, fn {k, v} -> [k, v] end))

  defp attributes(l) when is_list(l) and length(l) <= 50 do
    Enum.map(l, fn
      [k, v] when is_binary(k) and byte_size(k) in 1..256 -> {k, scalar(v)}
      _ -> throw({:invalid, "attributes are [key, value] pairs"})
    end)
  end

  defp attributes(_), do: throw({:invalid, "attributes must be an object or a list of pairs"})

  defp scalar(v) when is_binary(v) and byte_size(v) <= @max_text, do: v
  defp scalar(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(_), do: throw({:invalid, "attribute values are strings, numbers or booleans"})

  defp regex(nil), do: nil

  # only a syntax check: the vendor runs the pattern, Ket never matches with it
  # sobelow_skip ["DOS.Regex"]
  defp regex(s) when is_binary(s) and byte_size(s) <= 1024 do
    case :re.compile(s, [:unicode]) do
      {:ok, _} -> s
      _ -> throw({:invalid, "regex is not a valid regular expression"})
    end
  end

  defp regex(_), do: throw({:invalid, "regex must be a string of at most 1024 bytes"})

  defp matchers(nil), do: []

  defp matchers(l) when is_list(l) and length(l) <= 20 do
    Enum.map(l, fn
      [k, op, v] when is_binary(k) and op in @match_ops and is_binary(v) ->
        if op in ~w(=~ !~), do: regex(v)
        {k, op, v}

      %{"label" => k, "op" => op, "value" => v} ->
        hd(matchers([[k, op, v]]))

      _ ->
        throw(
          {:invalid,
           "matchers are [label, op, value] with op one of #{Enum.join(@match_ops, " ")}"}
        )
    end)
  end

  defp matchers(_), do: throw({:invalid, "matchers must be a list of at most 20"})
end
