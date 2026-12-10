defmodule KetWeb.Obs.Tempo do
  @moduledoc """
  The Tempo HTTP API over Ket's spans (21 §5.3.2), base `/obs/v1/tempo`, as Grafana's Tempo data source and Tempo
  clients call it: `GET /api/echo`, `/ready`, `/api/status/buildinfo`, `/api/traces/{id}` and
  `/api/v2/traces/{id}` (OTLP JSON, or protobuf when `Accept` asks for it), `/api/search` (`q`, `start`, `end`,
  `limit`, `spss`; the legacy `tags`, `minDuration`, `maxDuration`), `/api/search/tags`, `/api/v2/search/tags`,
  `/api/search/tag/{tag}/values`, `/api/v2/search/tag/{tag}/values`, `/api/metrics/query_range` and
  `/api/metrics/query`. Errors are plain text, as Tempo answers them.
  """

  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.TraceQL.Parser
  alias KetWeb.Obs
  alias KetWeb.Obs.Otlp

  # a Tempo version recent clients accept for TraceQL, streaming off and metrics on
  @version "2.7.0"

  @doc false
  def error(conn, e), do: Obs.text_error(conn, e)

  @doc false
  def handle(conn, method, path, ctx) when method in ["GET", "HEAD", "POST"],
    do: route(conn, path, ctx)

  def handle(conn, _method, _path, _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  defp route(conn, ["api", "echo"], _ctx),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(200, "echo")

  defp route(conn, ["ready"], _ctx),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(200, "ready")

  defp route(conn, ["api", "status", "buildinfo"], _ctx) do
    Obs.json(conn, 200, %{
      version: @version,
      revision: "ket-" <> to_string(Application.spec(:ket, :vsn)),
      branch: "ket",
      buildUser: "ket",
      buildDate: "",
      goVersion: "ket"
    })
  end

  defp route(conn, ["api", "traces", id], ctx), do: trace(conn, id, :v1, ctx)
  defp route(conn, ["api", "v2", "traces", id], ctx), do: trace(conn, id, :v2, ctx)
  defp route(conn, ["api", "search"], ctx), do: search(conn, ctx)
  defp route(conn, ["api", "search", "tags"], ctx), do: tags(conn, :v1, ctx)
  defp route(conn, ["api", "v2", "search", "tags"], ctx), do: tags(conn, :v2, ctx)
  defp route(conn, ["api", "search", "tag", tag, "values"], ctx), do: values(conn, tag, :v1, ctx)

  defp route(conn, ["api", "v2", "search", "tag", tag, "values"], ctx),
    do: values(conn, tag, :v2, ctx)

  defp route(conn, ["api", "metrics", "query_range"], ctx), do: metrics(conn, :range, ctx)
  defp route(conn, ["api", "metrics", "query"], ctx), do: metrics(conn, :instant, ctx)
  defp route(conn, _path, _ctx), do: error(conn, Error.new(:not_found, "404 page not found"))

  # ---- traces ----

  defp trace(conn, id, version, ctx) do
    q = conn.query_params

    with {:ok, w} <- Obs.window(q["start"], q["end"]),
         {:ok, %{trace: t}} <-
           Obs.traceql(conn, ctx, Map.merge(w, %{"kind" => "trace", "trace_id" => id})) do
      spans = Enum.map(t.spans, &Obs.span_ns/1)
      send_trace(conn, t.trace_id, spans, version, proto?(conn))
    else
      {:error, %Error{code: :not_found}} -> error(conn, Error.new(:not_found, "trace not found"))
      {:error, e} -> error(conn, e)
    end
  end

  defp proto?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(&String.contains?(&1, "application/protobuf"))
  end

  defp send_trace(conn, tid, spans, :v1, true), do: send_proto(conn, Otlp.proto(tid, spans))
  defp send_trace(conn, tid, spans, :v2, true), do: send_proto(conn, Otlp.proto_v2(tid, spans))

  defp send_trace(conn, tid, spans, :v1, false),
    do: Obs.json(conn, 200, %{batches: Otlp.json(tid, spans)})

  defp send_trace(conn, tid, spans, :v2, false),
    do: Obs.json(conn, 200, %{trace: %{resourceSpans: Otlp.json(tid, spans)}})

  defp send_proto(conn, bin) do
    conn |> put_resp_content_type("application/protobuf", nil) |> send_resp(200, bin)
  end

  # ---- search ----

  defp search(conn, ctx) do
    q = conn.query_params

    with {:ok, query} <- search_query(q),
         {:ok, w} <- Obs.window(q["start"], q["end"]),
         {:ok, limit} <- bounded(q["limit"], 1, ctx.settings["max_traces"], 20, "limit"),
         {:ok, spss} <- bounded(q["spss"], 1, 1000, 3, "spss"),
         {:ok, res} <-
           Obs.traceql(
             conn,
             ctx,
             Map.merge(w, %{"query" => query, "limit" => limit, "spss" => spss})
           ) do
      Obs.json(conn, 200, %{
        traces: Enum.map(res.traces, &trace_json/1),
        metrics: %{
          inspectedTraces: res.inspected,
          inspectedBytes: "0",
          completedJobs: 1,
          totalJobs: 1
        }
      })
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp search_query(%{"q" => q}) when is_binary(q) and q != "", do: {:ok, q}

  # legacy search: logfmt tags on any span plus the trace's duration bounds
  defp search_query(q) do
    with {:ok, conds} <- legacy_tags(q["tags"] || ""),
         {:ok, min} <- legacy_duration(q["minDuration"], "traceDuration >="),
         {:ok, max} <- legacy_duration(q["maxDuration"], "traceDuration <=") do
      case conds ++ min ++ max do
        [] -> {:ok, "{ }"}
        all -> {:ok, "{ " <> Enum.join(all, " && ") <> " }"}
      end
    end
  end

  defp legacy_tags(tags) do
    ~r/([^\s=]+)=("(?:[^"\\]|\\.)*"|\S+)/
    |> Regex.scan(tags, capture: :all_but_first)
    |> Enum.reduce_while({:ok, []}, fn [k, v], {:ok, acc} ->
      v =
        if String.starts_with?(v, ~s(")),
          do: v |> String.slice(1..-2//1) |> String.replace(~s(\\"), ~s(")),
          else: v

      case legacy_cond(k, v) do
        {:ok, c} -> {:cont, {:ok, acc ++ [c]}}
        err -> {:halt, err}
      end
    end)
  end

  defp legacy_cond("service.name", v),
    do: {:ok, "resource.service.name = #{Parser.quote_string(v)}"}

  defp legacy_cond("name", v), do: {:ok, "name = #{Parser.quote_string(v)}"}

  defp legacy_cond(k, v) when k in ["status.code", "status"] do
    if v in ~w(error ok unset),
      do: {:ok, "status = #{v}"},
      else: {:error, Error.new(:invalid_input, "invalid status #{inspect(v)}")}
  end

  defp legacy_cond("error", "true"), do: {:ok, "status = error"}

  defp legacy_cond(k, v) do
    if k =~ ~r/\A[A-Za-z0-9_.\-\/@]+\z/,
      do: {:ok, ".#{k} = #{Parser.quote_string(v)}"},
      else: {:error, Error.new(:invalid_input, "invalid tag #{inspect(k)}")}
  end

  defp legacy_duration(nil, _cmp), do: {:ok, []}
  defp legacy_duration("", _cmp), do: {:ok, []}

  defp legacy_duration(d, cmp) do
    case Parser.parse_duration(d) do
      {:ok, ns} -> {:ok, ["#{cmp} #{ns}ns"]}
      :error -> {:error, Error.new(:invalid_input, "invalid duration #{inspect(d)}")}
    end
  end

  defp bounded(nil, _lo, _hi, default, _name), do: {:ok, default}

  defp bounded(v, lo, hi, _default, name) do
    case Obs.int(v, lo, hi) do
      n when is_integer(n) -> {:ok, n}
      nil -> {:ok, lo}
      :error -> {:error, Error.new(:invalid_input, "#{name} must be #{lo}..#{hi}")}
    end
  end

  defp trace_json(t) do
    sets = Enum.map(t.spansets, &set_json/1)

    %{
      traceID: t.trace_id,
      rootServiceName: t.root_service,
      rootTraceName: t.root_name,
      startTimeUnixNano: t.start_ns,
      durationMs: t.duration_ms,
      spanSet: List.first(sets),
      spanSets: sets
    }
  end

  defp set_json(set) do
    %{
      matched: set.matched,
      attributes: Otlp.kvs_json(set.attributes),
      spans:
        Enum.map(set.spans, fn s ->
          %{
            spanID: s.span_id,
            name: s.name,
            startTimeUnixNano: s.start_ns,
            durationNanos: Integer.to_string(s.duration_ns),
            attributes: Otlp.kvs_json(Map.put(s.attributes, "service.name", s.service))
          }
        end)
    }
  end

  # ---- tags ----

  defp tags(conn, version, ctx) do
    q = conn.query_params

    with {:ok, w} <- Obs.window(q["start"], q["end"]),
         {:ok, %{tags: scopes}} <-
           Obs.traceql(conn, ctx, Map.merge(w, scope_input(q["scope"], version))) do
      case version do
        :v1 ->
          names = scopes |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort()
          Obs.json(conn, 200, %{tagNames: names})

        :v2 ->
          Obs.json(conn, 200, %{scopes: Enum.map(scopes, &%{name: &1.scope, tags: &1.tags})})
      end
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp scope_input(_scope, :v1), do: %{"kind" => "tags"}

  defp scope_input(s, :v2) when s in ["span", "resource", "intrinsic"],
    do: %{"kind" => "tags", "scope" => s}

  defp scope_input(_scope, :v2), do: %{"kind" => "tags"}

  defp values(conn, tag, version, ctx) do
    q = conn.query_params
    tag = if version == :v1, do: v1_tag(tag), else: tag

    with {:ok, w} <- Obs.window(q["start"], q["end"]),
         {:ok, %{values: values}} <-
           Obs.traceql(
             conn,
             ctx,
             Map.merge(w, %{"kind" => "tag_values", "tag" => tag})
             |> then(&if(q["q"] in [nil, ""], do: &1, else: Map.put(&1, "query", q["q"])))
           ) do
      case version do
        :v1 -> Obs.json(conn, 200, %{tagValues: Enum.map(values, & &1.value)})
        :v2 -> Obs.json(conn, 200, %{tagValues: values})
      end
    else
      {:error, e} -> error(conn, e)
    end
  end

  # v1 names are unscoped attributes or intrinsics
  defp v1_tag(tag) do
    if tag in Parser.intrinsics() or String.starts_with?(tag, "."), do: tag, else: "." <> tag
  end

  # ---- metrics ----

  defp metrics(conn, mode, ctx) do
    q = conn.query_params

    with {:ok, query} <- required(q["q"] || q["query"], "q"),
         {:ok, w} <- Obs.window(q["start"], q["end"]),
         {:ok, step} <- step(q["step"], w, mode),
         {:ok, res} <-
           Obs.traceql(
             conn,
             ctx,
             w |> Map.merge(%{"kind" => "metrics", "query" => query}) |> put_step(step)
           ) do
      series = Enum.map(res.series, &series_json(&1, mode))
      Obs.json(conn, 200, %{series: series, metrics: %{completedJobs: 1, totalJobs: 1}})
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp required(v, _name) when is_binary(v) and v != "", do: {:ok, v}
  defp required(_v, name), do: {:error, Error.new(:invalid_input, "#{name} is required")}

  # an instant query is one bucket over the whole range
  defp step(_step, %{"start" => s, "end" => e}, :instant) when is_binary(s) and is_binary(e) do
    {:ok, a, _} = DateTime.from_iso8601(s)
    {:ok, b, _} = DateTime.from_iso8601(e)
    {:ok, max(DateTime.diff(b, a, :millisecond), 1) / 1000}
  end

  defp step(_step, _w, :instant), do: {:ok, 3600}
  defp step(nil, _w, :range), do: {:ok, nil}
  defp step("", _w, :range), do: {:ok, nil}

  defp step(s, _w, :range) do
    case {Parser.parse_duration(s), Float.parse(s)} do
      {{:ok, ns}, _} -> {:ok, ns / 1.0e9}
      {_, {n, ""}} when n > 0 -> {:ok, n}
      _ -> {:error, Error.new(:invalid_input, "invalid step")}
    end
  end

  defp put_step(input, nil), do: input
  defp put_step(input, step), do: Map.put(input, "step_s", step)

  defp series_json(s, mode) do
    labels =
      s.labels |> Enum.sort() |> Enum.map(fn {k, v} -> %{key: k, value: Otlp.any_json(v)} end)

    prom =
      "{" <> Enum.map_join(Enum.sort(s.labels), ", ", fn {k, v} -> ~s(#{k}="#{v}") end) <> "}"

    case mode do
      :range ->
        %{
          labels: labels,
          promLabels: prom,
          samples:
            Enum.map(s.points, fn [t, v] -> %{timestampMs: Integer.to_string(t), value: v} end)
        }

      :instant ->
        %{
          labels: labels,
          promLabels: prom,
          value: s.points |> Enum.map(&List.last/1) |> Enum.sum()
        }
    end
  end
end
