defmodule Ket.Integrations.Obs.Prometheus do
  @moduledoc """
  The observability side of kind `prometheus` (21 §3.3–§3.4, #397; the kind module is
  `Ket.Integrations.Kinds.DataSources.Prometheus`; also Mimir, Thanos, VictoriaMetrics). Pull and backfill run
  `/api/v1/query_range` for each of the install's `metric_selectors` at `step_s` (default 60 s): Ket never pulls a
  whole metrics store, an install without selectors pulls nothing. Series become gauge points named by
  `__name__` (else the selector), the `job` label as the service. Federated `metric_range` builds PromQL
  (`promql/1`); labels use `/api/v1/labels` and `/api/v1/label/{name}/values`. Export: remote write 1.0
  (`/api/v1/write`, snappy protobuf, `Ket.Integrations.Obs.Wire.remote_write/1`, the default) or OTLP
  (`export_api: otlp`, `/api/v1/otlp/v1/metrics` on Prometheus ≥ 3 with its OTLP receiver on).
  """
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Wire}
  alias Ket.Obs.Query

  @name ~r/\A[a-zA-Z_:][a-zA-Z0-9_:]{0,255}\z/
  @label ~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,255}\z/
  @dotted ~r/\A[a-zA-Z_][a-zA-Z0-9_.:\/-]{0,255}\z/
  @max_series 500

  @matrix %{
    "push" => Obs.row(["metrics"]),
    "pull" => Obs.row(["metrics"], %{"page_size" => 11_000, "max_range_s" => 86_400}),
    "federated" => Obs.row(["metrics"], %{"page_size" => 11_000}),
    "backfill" => Obs.row(["metrics"], %{"page_size" => 11_000, "max_range_s" => 86_400}),
    "export" => Obs.row(["metrics"], %{"format" => "remote_write_1_0_or_otlp"}),
    "verify" => ["The Prometheus 3 OTLP receiver flag name (--web.enable-otlp-receiver)"]
  }

  def matrix, do: @matrix

  @doc "The Prometheus-only settings."
  def config_properties,
    do: %{
      "metric_selectors" => %{
        "type" => "array",
        "title" => "Pulled metrics",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 2048},
        "maxItems" => 50,
        "description" => "PromQL selectors, e.g. http_requests_total{job=\"api\"}"
      },
      "step_s" => %{
        "type" => "integer",
        "title" => "Step (seconds)",
        "minimum" => 1,
        "maximum" => 3600,
        "default" => 60
      },
      "export_api" => %{
        "type" => "string",
        "title" => "Export API",
        "enum" => ["remote_write", "otlp"],
        "default" => "remote_write"
      }
    }

  def push_guide(inst, _opts) do
    endpoint = Obs.base_url(inst, "http://prometheus:9090") <> "/api/v1/write"

    %{
      "collector" => %{"name" => "prometheusremotewrite", "config" => %{"endpoint" => endpoint}},
      "alloy" => %{
        "component" => "otelcol.exporter.prometheus",
        "body" => "forward_to = [prometheus.remote_write.vendor.receiver]"
      },
      "notes" => [
        "Alloy: add prometheus.remote_write \"vendor\" { endpoint { url = #{Jason.encode!(endpoint)} } }.",
        "Prometheus needs --web.enable-remote-write-receiver to take remote write."
      ]
    }
  end

  @doc """
  One pull page. `range` runs a `query_range` (`%{"query", "start", "end", "step"}`) and answers `{:ok, matrix}`, for
  a vendor whose PromQL is not behind the Prometheus HTTP API (`Ket.Integrations.Obs.SigNoz`).
  """
  def page(inst, %{from_ms: from, to_ms: to, limit: limit}, range \\ &range/2) do
    step = step(inst)

    # evaluation times on the step grid, so an overlapping re-read yields the same points (the anti-join's keys)
    start = div(from + step * 1000 - 1, step * 1000) * step * 1000
    q = %{"start" => secs(start), "end" => secs(to - 1), "step" => step}
    selectors = if start < to, do: inst.config["metric_selectors"] || [], else: []

    case Enum.reduce_while(selectors, {:ok, [], false}, &select(inst, q, range, &1, &2)) do
      {:ok, pts, full?} -> pulled(inst, pts, full?, limit)
      other -> other
    end
  end

  defp select(inst, q, range, sel, {:ok, acc, full?}) do
    case range.(inst, Map.put(q, "query", sel)) do
      {:ok, result} ->
        {:cont, {:ok, acc ++ points(result, sel), full? or length(result) >= @max_series}}

      failure ->
        {:halt, Common.failed(failure)}
    end
  end

  defp range(inst, params) do
    case Common.get(inst, "api/v1/query_range", params) do
      {:ok, %{"data" => %{"result" => result}}} when is_list(result) -> {:ok, result}
      {:ok, _} -> {:error, "the reply is not a Prometheus API result"}
      failure -> failure
    end
  end

  defp pulled(inst, pts, full?, limit) do
    pts = Enum.filter(pts, &Obs.service?(inst, &1["service"]))

    {:ok,
     %{
       request: Otlp.request("metrics", pts),
       count: length(pts),
       newest_ms: pts |> Enum.map(& &1["ts_ms"]) |> Enum.max(fn -> nil end),
       full: full? or length(pts) >= limit
     }}
  end

  defp step(inst) do
    case inst.config["step_s"] do
      n when is_integer(n) and n in 1..3600 -> n
      _ -> 60
    end
  end

  defp secs(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 3)

  @doc """
  A Prometheus matrix result as normalized points: `job` is the service (`service_name` / `service.name` for series
  written by OTLP), `__name__` the name.
  """
  def points(result, fallback_name) do
    for s <- result,
        labels = s["metric"] || %{},
        [t, v] <- List.wrap(s["values"] || [s["value"]]) do
      %{
        "name" => labels["__name__"] || fallback_name,
        "unit" => "",
        "service" => service(labels),
        "labels" => Map.delete(labels, "__name__"),
        "ts_ms" => round(t * 1000),
        "value" => num(v)
      }
    end
  end

  defp service(l), do: l["job"] || l["service_name"] || l["service.name"] || "prometheus"

  defp num(v) when is_number(v), do: v * 1.0

  defp num(v) when is_binary(v) do
    case Float.parse(v) do
      {n, ""} -> n
      _ -> 0.0
    end
  end

  defp num(_), do: 0.0

  def encode(inst, "metrics", req) do
    base =
      String.trim_trailing(inst.config["export_endpoint"] || inst.config["base_url"] || "", "/")

    case inst.config["export_api"] do
      "otlp" ->
        Common.otlp_wire(inst, "metrics", req, "/api/v1/otlp")

      _ ->
        {:ok,
         %{
           method: "POST",
           url: base <> "/api/v1/write",
           headers: [
             {"content-type", "application/x-protobuf"},
             {"content-encoding", "snappy"},
             {"x-prometheus-remote-write-version", "0.1.0"}
           ],
           body: req |> Otlp.points() |> Wire.remote_write()
         }}
    end
  end

  def encode(_inst, signal, _req), do: {:error, "prometheus receives metrics, not #{signal}"}

  # --- normalized queries -------------------------------------------------------------------------------------------

  @doc """
  Answers `metric_range` and metric `labels` queries. `opts` (vendors that delegate here): `:range` as in `page/3`,
  `:utf8` allows dotted metric and label names (`promql/2`).
  """
  def query(inst, q, opts)

  def query(inst, %Query.MetricRange{} = q, opts) do
    with {:ok, promql} <- promql(q, opts) do
      params = %{
        "query" => promql,
        "start" => secs(q.from_ms),
        "end" => secs(q.to_ms),
        "step" => q.step_s
      }

      case Keyword.get(opts, :range, &range/2).(inst, params) do
        {:ok, result} ->
          series = result |> Enum.take(@max_series) |> Enum.map(&series/1)
          {:ok, %{"series" => series, "partial" => length(result) > @max_series}}

        failure ->
          Common.query_failed(failure)
      end
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts) do
    {path, key} =
      cond do
        name == nil -> {"api/v1/labels", "names"}
        name =~ @label -> {"api/v1/label/#{name}/values", "values"}
        true -> {nil, nil}
      end

    if path do
      case Common.get(inst, path, %{"start" => secs(q.from_ms), "end" => secs(q.to_ms)}) do
        {:ok, %{"data" => list}} when is_list(list) -> {:ok, %{key => list}}
        _ -> {:ok, %{key => []}}
      end
    else
      {:error, "name must be a Prometheus label name"}
    end
  end

  def query(_inst, q, _opts), do: Common.unsupported("prometheus", q)

  defp series(s),
    do: %{
      "labels" => s["metric"] || %{},
      "points" => for([t, v] <- List.wrap(s["values"]), do: [round(t * 1000), num(v)])
    }

  @doc """
  The PromQL of a `metric_range` (names and labels checked, values quoted, never pasted). `utf8: true` also takes
  OpenTelemetry names (`http.server.duration`) and quotes them (`{"http.server.duration"}`, PromQL's UTF-8 syntax).
  """
  @spec promql(Query.MetricRange.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def promql(%Query.MetricRange{} = q, opts \\ []) do
    {name, label} = if opts[:utf8], do: {@dotted, @dotted}, else: {@name, @label}

    cond do
      not (q.name =~ name) ->
        {:error, "name must be a Prometheus metric name"}

      not Enum.all?(q.by, &(&1 =~ label)) or
          not Enum.all?(q.matchers, fn {k, _, _} -> k =~ label end) ->
        {:error, "label names must match [a-zA-Z_][a-zA-Z0-9_]*"}

      true ->
        ms = for {k, op, v} <- q.matchers, do: "#{label(k)}#{op}#{Common.quote_string(v)}"
        {:ok, aggregate(selector(q.name, ms), q.aggregation, Enum.map(q.by, &label/1))}
    end
  end

  defp selector(name, ms) do
    cond do
      not (name =~ @name) -> "{" <> Enum.join([Common.quote_string(name) | ms], ",") <> "}"
      ms == [] -> name
      true -> "#{name}{#{Enum.join(ms, ",")}}"
    end
  end

  defp label(k), do: if(k =~ @label, do: k, else: Common.quote_string(k))

  defp aggregate(sel, nil, _by), do: sel
  defp aggregate(sel, agg, []), do: "#{agg}(#{sel})"
  defp aggregate(sel, agg, by), do: "#{agg} by (#{Enum.join(by, ", ")}) (#{sel})"
end
