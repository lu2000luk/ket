defmodule Ket.Obs.Federation.Local do
  @moduledoc """
  The `local` federation source (21 §4.4): a normalized query (`Ket.Obs.Query`) answered from Ket's own tables
  through `Ket.Otel.Read` and `Ket.Otel.Metrics`, in the result shapes the kinds answer (string keys).

  What the local readers cannot express is left out and the answer is `partial`: attribute filters and a status
  other than `error` on `trace_search`, `regex` on `log_search` (Ket never runs a caller's pattern), matchers other
  than `=` on `metric_range`. Local spans and logs keep their extra fields (`resource`, `events`, `user_id`, ...).
  `labels` answers metric names (`__name__` values) and a metric's attribute keys from `otel_metrics`, and
  `service.name` values; other labels are empty.
  """
  alias Ket.Error
  alias Ket.Obs.Query
  alias Ket.Otel.{Metrics, Read}

  @doc "Answers `query` for `env_id`: `{:ok, result}` or `{:error, message}`. `opts` are the readers' options."
  @spec answer(String.t(), Query.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def answer(env_id, query, opts) do
    case fetch(env_id, query, opts) do
      {:ok, _} = ok -> ok
      {:error, %Error{code: :not_found}} -> {:error, "trace not found"}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  @doc "`answer/3` with the reader's `%Ket.Error{}`."
  @spec fetch(String.t(), Query.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def fetch(env_id, query, opts), do: run(env_id, query, opts)

  defp run(env_id, %Query.TraceGet{} = q, opts) do
    filters = Map.merge(%{links: []}, range(q.from_ms, q.to_ms))

    with {:ok, t} <- Read.trace(env_id, q.trace_id, filters, opts) do
      {:ok, %{"spans" => Enum.map(t.spans, &span(&1, t)), "partial" => t.truncated}}
    end
  end

  defp run(env_id, %Query.TraceSearch{} = q, opts) do
    filters =
      Map.merge(range(q.from_ms, q.to_ms), %{
        service: q.service,
        q: q.span_name,
        errors: q.status == "error",
        min_duration_ms: q.min_duration_ms,
        max_duration_ms: q.max_duration_ms,
        order: if(q.order == "slowest", do: :slowest),
        limit: min(q.limit, 200)
      })

    with {:ok, page} <- Read.traces(env_id, filters, opts) do
      {:ok,
       %{
         "traces" => Enum.map(page.traces, &summary/1),
         "partial" => q.attributes != [] or q.status in ["ok", "unset"] or q.limit > 200
       }}
    end
  end

  defp run(env_id, %Query.LogSearch{} = q, opts) do
    filters =
      Map.merge(range(q.from_ms, q.to_ms), %{
        severity: if(q.min_severity && q.min_severity > 0, do: q.min_severity),
        service: if(length(q.services) == 1, do: hd(q.services)),
        q: q.contains,
        trace_id: q.trace_id,
        attributes: q.attributes,
        limit: min(q.limit, 500)
      })

    with {:ok, page} <- Read.logs(env_id, filters, Keyword.put(opts, :time_ns, true)) do
      logs =
        page.logs
        |> Enum.filter(
          &((q.services == [] or &1.service in q.services) and
              (q.max_severity == nil or &1.severity_number <= q.max_severity))
        )
        |> Enum.map(&log/1)

      {:ok, %{"logs" => logs, "partial" => q.regex != nil or q.limit > 500}}
    end
  end

  defp run(env_id, %Query.MetricRange{} = q, opts) do
    {eq, other} = Enum.split_with(q.matchers, fn {_k, op, _v} -> op == "=" end)

    spec = %{
      "name" => q.name,
      "aggregation" => q.aggregation || "avg",
      "group_by" => List.first(q.by),
      "filters" => for({k, _op, v} <- eq, do: %{"key" => k, "value" => v}),
      "from" => dt(q.from_ms),
      "to" => dt(q.to_ms),
      "interval" => interval(q.step_s)
    }

    with {:ok, r} <- Metrics.query(env_id, spec, opts) do
      series = Enum.map(r.series, &series(&1, q.name, List.first(q.by)))
      {:ok, %{"series" => series, "partial" => other != [] or length(q.by) > 1}}
    end
  end

  defp run(env_id, %Query.Labels{signal: "metrics", name: name} = q, opts) do
    with {:ok, metrics} <- Metrics.names(env_id, %{since: dt(q.from_ms)}, opts) do
      {:ok, metric_labels(metrics, name)}
    end
  end

  defp run(env_id, %Query.Labels{signal: "traces", name: "service.name"} = q, opts) do
    with {:ok, page} <- Read.traces(env_id, Map.put(range(q.from_ms, q.to_ms), :limit, 1), opts) do
      {:ok, %{"values" => page.services || []}}
    end
  end

  defp run(_env_id, %Query.Labels{name: nil}, _opts), do: {:ok, %{"names" => ["service.name"]}}
  defp run(_env_id, %Query.Labels{}, _opts), do: {:ok, %{"values" => []}}

  defp series(s, name, group) do
    labels = if group, do: %{group => s.breakdown || ""}, else: %{}

    %{
      "labels" => Map.put(labels, "__name__", name),
      "points" => for(%{ts: ts, value: v} <- s.data, v != nil, do: [ts * 1000, v])
    }
  end

  defp metric_labels(metrics, nil),
    do: %{"names" => metrics |> Enum.flat_map(& &1.attribute_keys) |> Enum.uniq() |> Enum.sort()}

  defp metric_labels(metrics, "__name__"), do: %{"values" => Enum.map(metrics, & &1.name)}

  defp metric_labels(metrics, "service.name"),
    do: %{"values" => metrics |> Enum.flat_map(& &1.services) |> Enum.uniq() |> Enum.sort()}

  defp metric_labels(_metrics, _name), do: %{"values" => []}

  defp span(s, t) do
    %{
      "trace_id" => t.trace_id,
      "span_id" => s.span_id,
      "parent_span_id" => s.parent_span_id,
      "name" => s.name,
      "kind" => s.kind,
      "status" => s.status,
      "status_message" => s.status_message,
      "service" => s.service,
      "scope" => s.scope,
      "start_ns" => t.start_ns + s.offset_ns,
      "duration_ns" => s.duration_ns,
      "attributes" => s.attributes,
      "resource" => s.resource,
      "events" => Enum.map(s.events, &stringify/1),
      "links" => s.links,
      "user_id" => s.user_id,
      "distinct_id" => s.distinct_id,
      "session_id" => s.session_id
    }
  end

  defp summary(t),
    do: %{
      "trace_id" => t.trace_id,
      "root_service" => t.root_service,
      "root_name" => t.root_name,
      "start_ms" => DateTime.to_unix(t.start, :millisecond),
      "duration_ms" => t.duration_ms,
      "span_count" => t.span_count,
      "error_count" => t.error_count,
      "user_id" => t.user_id
    }

  defp log(l),
    do: %{
      "time_ns" => l.time_ns,
      "service" => l.service,
      "severity_number" => l.severity_number,
      "severity_text" => l.severity,
      "body" => l.body,
      "event_name" => l.event_name,
      "trace_id" => l.trace_id,
      "span_id" => l.span_id,
      "scope" => l.scope,
      "attributes" => l.attributes,
      "resource" => l.resource,
      "user_id" => l.user_id,
      "distinct_id" => l.distinct_id
    }

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp range(nil, nil), do: %{}
  defp range(from, to), do: %{from: dt(from), to: dt(to)}

  defp dt(nil), do: nil
  defp dt(ms), do: DateTime.from_unix!(ms, :millisecond)

  defp interval(step) when step <= 60, do: "minute"
  defp interval(step) when step <= 3600, do: "hour"
  defp interval(_step), do: "day"
end
