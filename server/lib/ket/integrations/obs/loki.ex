defmodule Ket.Integrations.Obs.Loki do
  @moduledoc """
  The observability side of kind `loki` (21 §3.3–§3.4, #397; the kind module is
  `Ket.Integrations.Kinds.DataSources.Loki`): pull and backfill page `/loki/api/v1/query_range` (`direction=forward`,
  `limit` ≤ 5000) with the install's `log_selector` (default every stream with a `service_name`); stream labels
  become the record's service (`service_name`, else `job`), severity (`level`, `detected_level`, `severity_text`),
  trace and span ids and attributes. Federated `log_search` builds LogQL (`logql/1`: the stream selector, line
  filters, label filters; severity is filtered after fetching); labels use `/labels` and `/label/{name}/values`.
  Export: OTLP/HTTP to `/otlp/v1/logs` (Loki ≥ 3.0, the default) or the push API (`export_api: push`).
  """
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Wire}
  alias Ket.Obs.Query

  @label ~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,255}\z/
  @severities %{
    "trace" => 1,
    "debug" => 5,
    "info" => 9,
    "information" => 9,
    "warn" => 13,
    "warning" => 13,
    "error" => 17,
    "err" => 17,
    "fatal" => 21,
    "critical" => 21
  }
  @level_labels ~w(level detected_level severity_text severity)

  @matrix %{
    "push" => Obs.row(["logs"]),
    "pull" => Obs.row(["logs"], %{"page_size" => 5000, "max_range_s" => 86_400}),
    "federated" => Obs.row(["logs"], %{"page_size" => 5000}),
    "backfill" => Obs.row(["logs"], %{"page_size" => 5000, "max_range_s" => 86_400}),
    "export" => Obs.row(["logs"], %{"format" => "otlp_or_push"}),
    "verify" => []
  }

  def matrix, do: @matrix

  @doc "The Loki-only settings."
  def config_properties,
    do: %{
      "log_selector" => %{
        "type" => "string",
        "maxLength" => 4096,
        "title" => "Pulled streams",
        "default" => ~s({service_name=~".+"}),
        "description" => "A LogQL stream selector"
      },
      "export_api" => %{
        "type" => "string",
        "title" => "Export API",
        "enum" => ["otlp", "push"],
        "default" => "otlp"
      }
    }

  def push_guide(inst, _opts) do
    endpoint = Obs.base_url(inst, "http://loki:3100") <> "/otlp"

    %{
      "collector" => %{"name" => "otlphttp/loki", "config" => %{"endpoint" => endpoint}},
      "alloy" => %{
        "component" => "otelcol.exporter.otlphttp",
        "body" => "client {\n  endpoint = #{Jason.encode!(endpoint)}\n}"
      },
      "notes" => [
        "Loki 3.0 and later take OTLP logs on /otlp; older Loki needs the loki exporter."
      ]
    }
  end

  def page(inst, %{from_ms: from, to_ms: to, limit: limit}) do
    q = %{
      "query" => inst.config["log_selector"] || ~s({service_name=~".+"}),
      "start" => from * 1_000_000,
      "end" => to * 1_000_000 - 1,
      "limit" => min(limit, 5000),
      "direction" => "forward"
    }

    case Common.get(inst, "loki/api/v1/query_range", q) do
      {:ok, %{"data" => %{"resultType" => "streams", "result" => streams}}} ->
        records =
          streams
          |> records()
          |> Enum.filter(&Obs.service?(inst, &1["service"]))
          |> Enum.uniq_by(&{&1["time_ns"], &1["body"], &1["service"]})

        lines = streams |> Enum.map(&length(List.wrap(&1["values"]))) |> Enum.sum()
        newest = records |> Enum.map(&div(&1["time_ns"], 1_000_000)) |> Enum.max(fn -> nil end)

        {:ok,
         %{
           request: Otlp.request("logs", records),
           count: length(records),
           newest_ms: newest,
           full: lines >= min(limit, 5000)
         }}

      {:ok, _} ->
        {:error, "the reply is not a Loki streams result"}

      {:error, :not_found} ->
        {:error, "not found (HTTP 404): check the base URL"}

      other ->
        other
    end
  end

  @doc "Loki streams as normalized log records."
  def records(streams) do
    for st <- List.wrap(streams),
        labels = st["stream"] || %{},
        [ts, line | rest] <- List.wrap(st["values"]),
        do: record(ts, line, Map.merge(labels, List.first(rest) || %{}))
  end

  defp record(ts, line, all) do
    level = Enum.find_value(@level_labels, "", &all[&1])

    %{
      "time_ns" => Otlp.int(ts) || 0,
      "service" => all["service_name"] || all["job"] || "unknown_service",
      "severity_text" => level,
      "severity_number" => Map.get(@severities, String.downcase(level), 0),
      "body" => line,
      "trace_id" => Otlp.hex(all["trace_id"] || all["traceid"]),
      "span_id" => Otlp.hex(all["span_id"] || all["spanid"]),
      "attributes" =>
        Map.drop(all, ~w(service_name trace_id span_id traceid spanid) ++ @level_labels),
      "resource" => %{}
    }
  end

  def encode(inst, "logs", req) do
    case inst.config["export_api"] do
      "push" ->
        base =
          String.trim_trailing(
            inst.config["export_endpoint"] || inst.config["base_url"] || "",
            "/"
          )

        {:ok,
         %{
           method: "POST",
           url: base <> "/loki/api/v1/push",
           headers: [{"content-type", "application/json"}],
           body: req |> Otlp.logs() |> Wire.loki_push() |> Jason.encode!()
         }}

      _ ->
        Common.otlp_wire(inst, "logs", req, "/otlp")
    end
  end

  def encode(_inst, signal, _req), do: {:error, "loki receives logs, not #{signal}"}

  # --- normalized queries -------------------------------------------------------------------------------------------

  def query(inst, %Query.LogSearch{} = q, _opts) do
    case Enum.find(q.attributes, fn {k, _} -> not (String.replace(k, ".", "_") =~ @label) end) do
      nil -> log_search(inst, q)
      {k, _} -> {:error, "attribute #{inspect(k)} is not a Loki label name"}
    end
  end

  def query(inst, %Query.Labels{signal: "logs", name: nil} = q, _opts),
    do: values(inst, "loki/api/v1/labels", q, "names")

  def query(inst, %Query.Labels{signal: "logs", name: name} = q, _opts) do
    if name =~ @label,
      do: values(inst, "loki/api/v1/label/#{name}/values", q, "values"),
      else: {:error, "name must be a Loki label name"}
  end

  def query(_inst, q, _opts), do: Common.unsupported("loki", q)

  defp log_search(inst, q) do
    params = %{
      "query" => logql(q),
      "start" => q.from_ms * 1_000_000,
      "end" => q.to_ms * 1_000_000,
      "limit" => min(q.limit, 5000),
      "direction" => q.direction
    }

    case Common.get(inst, "loki/api/v1/query_range", params) do
      {:ok, %{"data" => %{"result" => streams}}} ->
        all = records(streams)
        kept = Enum.filter(all, &severity?(&1, q))
        logs = kept |> sort(q.direction) |> Enum.take(q.limit) |> Enum.map(&view/1)

        {:ok,
         %{
           "logs" => logs,
           "partial" => length(kept) < length(all) and length(all) >= min(q.limit, 5000)
         }}

      {:rate_limited, _} ->
        {:error, "rate limited (HTTP 429)"}

      {:error, m} when is_binary(m) ->
        {:error, m}

      _ ->
        {:error, "the reply is not a Loki streams result"}
    end
  end

  defp values(inst, path, q, key) do
    params = %{"start" => q.from_ms * 1_000_000, "end" => q.to_ms * 1_000_000}

    case Common.get(inst, path, params) do
      {:ok, %{"data" => list}} when is_list(list) -> {:ok, %{key => list}}
      _ -> {:ok, %{key => []}}
    end
  end

  defp severity?(r, q) do
    n = r["severity_number"]

    (q.min_severity == nil or n >= q.min_severity) and
      (q.max_severity == nil or n <= q.max_severity)
  end

  defp sort(rs, "forward"), do: Enum.sort_by(rs, & &1["time_ns"])
  defp sort(rs, _), do: Enum.sort_by(rs, & &1["time_ns"], :desc)

  defp view(r),
    do: %{
      "time_ns" => r["time_ns"],
      "service" => r["service"],
      "severity_number" => r["severity_number"],
      "severity_text" => r["severity_text"],
      "body" => r["body"],
      "trace_id" => r["trace_id"],
      "span_id" => r["span_id"],
      "attributes" => r["attributes"]
    }

  @doc "The LogQL of a `log_search` (values quoted, label names checked, never pasted)."
  def logql(%Query.LogSearch{} = q) do
    selector =
      case q.services do
        [] ->
          ~s({service_name=~".+"})

        svcs ->
          "{service_name=~#{Common.quote_string(Common.re2_alternation(svcs))}}"
      end

    pipeline =
      [
        q.contains && "|= #{Common.quote_string(q.contains)}",
        q.regex && "|~ #{Common.quote_string(q.regex)}",
        q.trace_id && "| trace_id=#{Common.quote_string(q.trace_id)}"
      ] ++
        for {k, v} <- q.attributes,
            key = String.replace(k, ".", "_"),
            key =~ @label,
            do: "| #{key}=#{Common.quote_string(v)}"

    Enum.join([selector | Enum.reject(pipeline, &is_nil/1)], " ")
  end
end
