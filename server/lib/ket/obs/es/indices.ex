defmodule Ket.Obs.ES.Indices do
  @moduledoc """
  The indices of the Elasticsearch API (21 §5.3.5) and their fields. Documents are flattened ECS-like objects:
  each index has fixed fields (`{name, type, sql}`) and dynamic ones under a prefix (`attributes.*`,
  `resource.*`, `properties.*`) read from a JSON text column or a map column.

  | index | table | `_id` |
  |---|---|---|
  | `ket-logs` | `otel_logs` | the record's nanoseconds |
  | `ket-spans` | `otel_spans` | the span id |
  | `ket-metrics` | `otel_metrics` | `<series_hash>-<unix ms>` |
  | `ket-events` | `events` | the event uuid |
  | `ket-requests` | `request_traces` | the `req_` id |

  Without pii:read the identity fields (`distinct_id`, the request's `ip` and `user_agent`) and the masked
  attribute or property keys read `[masked]`, and a query, aggregation or sort on them is `forbidden`.
  """

  alias Ket.Obs.LogQL.Streams

  @names ~w(ket-logs ket-spans ket-metrics ket-events ket-requests)

  @doc "Every index name."
  def names, do: @names

  @doc """
  The indices an index expression names (`ket-logs`, `ket-*`, `*`, `_all`, comma lists; `-pattern` excludes).
  `{:ok, [name]}`, or `:error` when nothing matches.
  """
  @spec resolve(String.t()) :: {:ok, [String.t()]} | :error
  def resolve(expr) when is_binary(expr) do
    {excl, incl} =
      expr
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.split_with(&String.starts_with?(&1, "-"))

    names =
      incl
      |> Enum.flat_map(&matching/1)
      |> Enum.uniq()
      |> Enum.reject(fn n -> Enum.any?(excl, &glob?(String.trim_leading(&1, "-"), n)) end)

    if names == [], do: :error, else: {:ok, names}
  end

  def resolve(_expr), do: :error

  defp matching(p) when p in ["_all", "*"], do: @names
  defp matching(p), do: Enum.filter(@names, &glob?(p, &1))

  @doc false
  def glob?(pattern, name) do
    re = pattern |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
    Regex.match?(~r/\A#{re}\z/, name)
  end

  @doc "The index's table."
  def table("ket-logs"), do: "otel_logs"
  def table("ket-spans"), do: "otel_spans"
  def table("ket-metrics"), do: "otel_metrics"
  def table("ket-events"), do: "events"
  def table("ket-requests"), do: "request_traces"

  @doc "The SQL of a document's `_id`."
  def id_sql("ket-logs"), do: "toString(time_ns)"
  def id_sql("ket-spans"), do: "span_id"

  def id_sql("ket-metrics"),
    do: "concat(toString(series_hash), '-', toString(toUnixTimestamp64Milli(ts)))"

  def id_sql("ket-events"), do: "toString(uuid)"
  def id_sql("ket-requests"), do: "toString(request_id)"

  @doc "The fields a bare query_string term searches."
  def default_fields("ket-logs"), do: ["message"]
  def default_fields("ket-spans"), do: ["name", "status.message"]
  def default_fields("ket-metrics"), do: ["metric.name"]
  def default_fields("ket-events"), do: ["event", "url"]
  def default_fields("ket-requests"), do: ["route", "error.code"]

  @doc "The fixed fields: `[{name, type, sql}]` (`type` `:date`, `:keyword`, `:text`, `:long`, `:double`)."
  @spec fields(String.t()) :: [{String.t(), atom(), String.t()}]
  def fields("ket-logs") do
    [
      {"@timestamp", :date, "ts"},
      {"message", :text, "body"},
      {"log.level", :keyword, level_sql()},
      {"severity_number", :long, "severity_number"},
      {"severity_text", :keyword, "severity_text"},
      {"service.name", :keyword, "service_name"},
      {"trace.id", :keyword, "trace_id"},
      {"span.id", :keyword, "span_id"},
      {"event.name", :keyword, "event_name"},
      {"scope.name", :keyword, "scope_name"}
    ]
  end

  def fields("ket-spans") do
    d = Ket.Analytics.dialect()

    [
      {"@timestamp", :date, "ts"},
      {"trace.id", :keyword, "trace_id"},
      {"span.id", :keyword, "span_id"},
      {"parent.id", :keyword, "parent_span_id"},
      {"name", :keyword, "name"},
      {"kind", :keyword,
       d.multi_if([
         "kind = 1",
         "'internal'",
         "kind = 2",
         "'server'",
         "kind = 3",
         "'client'",
         "kind = 4",
         "'producer'",
         "kind = 5",
         "'consumer'",
         "'unspecified'"
       ])},
      {"status.code", :keyword,
       d.multi_if(["status_code = 1", "'ok'", "status_code = 2", "'error'", "'unset'"])},
      {"status.message", :text, "status_message"},
      {"service.name", :keyword, "service_name"},
      {"duration_ns", :long, "duration_ns"},
      {"duration_ms", :double, "(duration_ns / 1000000)"},
      {"scope.name", :keyword, "scope_name"}
    ]
  end

  def fields("ket-metrics") do
    [
      {"@timestamp", :date, "ts"},
      {"metric.name", :keyword, "name"},
      {"metric.kind", :keyword, "kind"},
      {"metric.unit", :keyword, "unit"},
      {"service.name", :keyword, "service_name"},
      {"value", :double, "value"},
      {"count", :long, "count"},
      {"sum", :double, "sum"},
      {"min", :double, "min"},
      {"max", :double, "max"}
    ]
  end

  def fields("ket-events") do
    [
      {"@timestamp", :date, "ts"},
      {"event", :keyword, "event"},
      {"distinct_id", :keyword, "distinct_id"},
      {"session_id", :keyword, "toString(session_id)"},
      {"source", :keyword,
       Ket.Analytics.dialect().json_scalar("toJSONString(properties)", "$source")},
      {"lib", :keyword, "lib"},
      {"os", :keyword, "os"},
      {"browser", :keyword, "browser"},
      {"device_type", :keyword, "device_type"},
      {"country_code", :keyword, "country_code"},
      {"url", :keyword, "url"},
      {"pathname", :keyword, "pathname"}
    ]
  end

  def fields("ket-requests") do
    [
      {"@timestamp", :date, "ts"},
      {"request.id", :keyword, "toString(request_id)"},
      {"trace.id", :keyword, "trace_id"},
      {"type", :keyword, "type"},
      {"route", :keyword, "route"},
      {"method", :keyword, "method"},
      {"status", :long, "status"},
      {"error.code", :keyword, "error_code"},
      {"duration_ms", :double, "(duration_us / 1000)"},
      {"ttfb_ms", :double, "(ttfb_us / 1000)"},
      {"bytes_in", :long, "bytes_in"},
      {"bytes_out", :long, "bytes_out"},
      {"source", :keyword, "source"},
      {"model", :keyword, "model"},
      {"alias", :keyword, "alias"},
      {"provider", :keyword, "provider"},
      {"keep_reason", :keyword, "keep_reason"},
      {"node", :keyword, "node"},
      {"country", :keyword, "country"},
      {"ip", :keyword, "ip"},
      {"user_agent", :keyword, "user_agent"},
      {"distinct_id", :keyword, "distinct_id"}
    ]
  end

  @doc "The fixed fields masked without pii:read."
  def pii_fields("ket-events"), do: ["distinct_id"]
  def pii_fields("ket-requests"), do: ["ip", "user_agent", "distinct_id"]
  def pii_fields(_index), do: []

  @doc "Dynamic fields: `[{prefix, column, :json | :map}]`."
  def dynamic("ket-logs"),
    do: [{"attributes", "attrs", :json}, {"resource", "resource_attrs", :json}]

  def dynamic("ket-spans"),
    do: [{"attributes", "attrs", :json}, {"resource", "resource_attrs", :json}]

  def dynamic("ket-metrics"),
    do: [{"attributes", "attrs", :map}, {"resource", "resource_attrs", :json}]

  def dynamic("ket-events"), do: [{"properties", "toJSONString(properties)", :json}]
  def dynamic("ket-requests"), do: []

  @doc """
  A field of `index`: `{:ok, %{name, type, sql, key}}` (`key`: the attribute key of a dynamic field), or
  `:unmapped` (queries on it match nothing, as on an unmapped field).
  """
  @spec field(String.t(), String.t()) :: {:ok, map()} | :unmapped
  def field(index, name) do
    case List.keyfind(fields(index), name, 0) do
      {^name, type, sql} -> {:ok, %{name: name, type: type, sql: sql, key: nil}}
      nil -> dynamic_field(index, name)
    end
  end

  defp dynamic_field(index, name) do
    Enum.find_value(dynamic(index), :unmapped, fn {prefix, col, kind} ->
      case String.split(name, prefix <> ".", parts: 2) do
        ["", key] when key != "" ->
          {:ok, %{name: name, type: :keyword, sql: {kind, col, key}, key: key}}

        _ ->
          nil
      end
    end)
  end

  defp level_sql, do: Streams.label_sql(:logs, "level")
end
