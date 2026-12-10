defmodule Ket.Ops.Otel.TracesGet do
  @moduledoc """
  Op `otel_traces.get` (12 §6.4): one OpenTelemetry trace with its spans (the waterfall) and the AI proxy requests
  and crash occurrences that carry its trace id (only those the caller may read).
  """

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Obs.Federation
  alias Ket.Obs.Query
  alias Ket.Ops.Obs.Common, as: ObsCommon
  alias Ket.Ops.Otel.{Common, Span}
  alias Ket.Otel.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        trace_id: %Schema{
          type: :string,
          minLength: 32,
          maxLength: 32,
          description: "32 hex characters"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "optional: spans that started >= from"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "optional: spans that started < to"
        },
        federated: %Schema{
          type: :boolean,
          description:
            "also ask the federated sources (obs.sources) when the trace is not here or a span's parent is " <>
              "missing, and merge their spans in (each span's source says where it came from)"
        }
      },
      required: [:env_id, :trace_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesGetOutput",
      type: :object,
      properties: %{
        trace_id: %Schema{type: :string},
        start: %Schema{type: :string, format: :"date-time"},
        start_ns: %Schema{type: :integer, description: "the first span's start, unix nanoseconds"},
        duration_ms: %Schema{type: :number},
        span_count: %Schema{type: :integer},
        error_count: %Schema{type: :integer},
        services: %Schema{type: :array, items: %Schema{type: :string}},
        spans: %Schema{type: :array, items: Span, description: "start order; at most 5000"},
        truncated: %Schema{type: :boolean, description: "the trace has more than 5000 spans"},
        sources: %Schema{
          type: :array,
          nullable: true,
          items: ObsCommon.SourceStatus,
          description: "with federated: every source asked and how it answered (null otherwise)"
        },
        ai_requests: %Schema{
          type: :array,
          nullable: true,
          description: "AI proxy requests of this trace (null without ai:read)",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "`air_` id"},
              ts: %Schema{type: :string, format: :"date-time"},
              span_id: %Schema{type: :string, nullable: true, description: "the inbound span"},
              model: %Schema{type: :string},
              status: %Schema{type: :string},
              latency_ms: %Schema{type: :integer, nullable: true}
            }
          }
        },
        crashes: %Schema{
          type: :array,
          nullable: true,
          description: "crash occurrences of this trace (null without crashes:read)",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "event id (UUID)"},
              ts: %Schema{type: :string, format: :"date-time"},
              level: %Schema{type: :string},
              exception_type: %Schema{type: :string},
              message: %Schema{type: :string},
              issue_id: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "otel_traces.get",
    summary: "Get an OpenTelemetry trace with its spans",
    description: """
    Returns one trace the environment received over OTLP: start, duration, span and error counts, services and its
    spans in start order (at most 5000; `truncated` past that), each with parent, name, kind, status, service,
    offset_ns from the trace start, duration_ns, attributes, resource attributes, events and links. Also the AI proxy
    requests (`air_` ids, for ai:read) and crash occurrences (for crashes:read) whose trace id matches. Optional
    from/to bound the read. federated: true also asks the federated sources (Tempo, Jaeger, peers, ...) when the
    trace is missing here or has spans whose parent is missing, merges their spans into one tree (span source) and
    lists the sources asked. Without pii:read distinct_id is null and PII in crash messages and federated spans is
    masked. `not_found` when no source has that trace id.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/otel/traces/:trace_id"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          trace_id: "5b8efff798038103d269b633813fc60c"
        },
        output: %{
          trace_id: "5b8efff798038103d269b633813fc60c",
          start: "2026-11-20T10:00:00.123Z",
          duration_ms: 250.0,
          span_count: 1,
          error_count: 0,
          services: ["checkout"],
          spans: [
            %{
              span_id: "eee19b7ec3c1b174",
              parent_span_id: nil,
              name: "POST /cart/checkout",
              kind: "server",
              status: "ok",
              status_message: nil,
              service: "checkout",
              scope: "io.opentelemetry.http",
              ts: "2026-11-20T10:00:00.123Z",
              offset_ns: 0,
              duration_ns: 250_000_000,
              attributes: %{"http.request.method" => "POST", "http.response.status_code" => 200},
              resource: %{"service.name" => "checkout"},
              events: [],
              links: [],
              user_id: nil,
              distinct_id: nil,
              session_id: nil
            }
          ],
          truncated: false,
          ai_requests: [],
          crashes: []
        },
        note: "a one-span trace"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    links =
      Enum.filter(
        [ai_requests: "ai:read", crashes: "crashes:read"],
        &Ket.Authz.can?(actor, elem(&1, 1), target)
      )

    filters = %{from: input.from, to: input.to, links: Keyword.keys(links)}
    read_opts = Common.read_opts(actor, opts)
    local = Read.trace(target.env_id, input.trace_id, filters, read_opts)

    if input.federated == true,
      do: federate(actor, target, input, local, read_opts),
      else: with({:ok, trace} <- local, do: {:ok, mask(trace, read_opts[:mask_pii], target)})
  end

  # 21 §4.5: a trace missing here, or with a span whose parent is missing, is completed from the other sources
  defp federate(actor, target, input, local, read_opts) do
    case local do
      {:ok, trace} ->
        if missing_parent?(trace.spans),
          do: remote(actor, target, input, trace, read_opts),
          else: {:ok, trace |> mask(read_opts[:mask_pii], target) |> local_only()}

      {:error, %Ket.Error{code: :not_found}} ->
        remote(actor, target, input, nil, read_opts)

      error ->
        error
    end
  end

  defp missing_parent?(spans) do
    ids = MapSet.new(spans, & &1.span_id)
    Enum.any?(spans, &(&1.parent_span_id != nil and not MapSet.member?(ids, &1.parent_span_id)))
  end

  defp local_only(trace),
    do:
      Map.merge(trace, %{
        spans: Enum.map(trace.spans, &Map.put(&1, :source, "local")),
        sources: [local_status(trace)]
      })

  defp local_status(trace),
    do: %{
      ObsCommon.status_example("local", "local", "ket", length((trace && trace.spans) || []))
      | took_ms: 0
    }

  defp remote(actor, target, input, local, read_opts) do
    {:ok, q} = Query.new("trace_get", hint(input))

    with {:ok, fed} <-
           Federation.query(target, q,
             except: ["local"],
             mask: ObsCommon.mask(actor, target),
             read_opts: read_opts
           ) do
      spans = fed["result"]["spans"]
      statuses = [local_status(local) | Enum.map(fed["sources"], &ObsCommon.source/1)]

      if local == nil and spans == [],
        do: {:error, Ket.Error.new(:not_found, "trace not found")},
        else: {:ok, merged(mask_local(local, read_opts, target), spans, statuses, q.trace_id)}
    end
  end

  defp mask_local(nil, _read_opts, _target), do: nil
  defp mask_local(trace, read_opts, target), do: mask(trace, read_opts[:mask_pii], target)

  defp hint(%{trace_id: tid, from: %DateTime{} = f, to: %DateTime{} = t}),
    do: %{
      "trace_id" => tid,
      "from_ms" => DateTime.to_unix(f, :millisecond),
      "to_ms" => DateTime.to_unix(t, :millisecond)
    }

  defp hint(%{trace_id: tid}), do: %{"trace_id" => tid}

  @kinds ~w(unspecified internal server client producer consumer)

  defp merged(local, remote, statuses, tid) do
    mine =
      if local,
        do:
          Enum.map(
            local.spans,
            &Map.merge(&1, %{start_ns: local.start_ns + &1.offset_ns, source: "local"})
          ),
        else: []

    ids = MapSet.new(mine, & &1.span_id)
    extra = for s <- remote, not MapSet.member?(ids, s["span_id"]), do: remote_span(s)
    spans = Enum.sort_by(mine ++ extra, &{&1.start_ns, &1.span_id})
    start = spans |> Enum.map(& &1.start_ns) |> Enum.min()
    finish = spans |> Enum.map(&(&1.start_ns + &1.duration_ns)) |> Enum.max()

    Map.merge(local || %{truncated: false, ai_requests: [], crashes: []}, %{
      trace_id: tid,
      start: DateTime.from_unix!(div(start, 1_000_000), :millisecond),
      start_ns: start,
      duration_ms: (finish - start) / 1_000_000,
      span_count: length(spans),
      error_count: Enum.count(spans, &(&1.status == "error")),
      services: spans |> Enum.map(& &1.service) |> Enum.uniq(),
      spans:
        Enum.map(
          spans,
          &(&1 |> Map.put(:offset_ns, &1.start_ns - start) |> Map.delete(:start_ns))
        ),
      sources: statuses
    })
  end

  defp remote_span(s) do
    start = s["start_ns"] || 0

    %{
      span_id: s["span_id"],
      parent_span_id: s["parent_span_id"],
      name: s["name"] || "",
      kind: if(s["kind"] in @kinds, do: s["kind"], else: "unspecified"),
      status: if(s["status"] in ~w(ok error), do: s["status"], else: "unset"),
      status_message: s["status_message"],
      service: s["service"] || "",
      scope: nil,
      start_ns: start,
      ts: DateTime.from_unix!(div(start, 1_000_000), :millisecond),
      duration_ns: s["duration_ns"] || 0,
      attributes: s["attributes"] || %{},
      resource: s["resource"] || %{},
      events: [],
      links: [],
      user_id: nil,
      distinct_id: nil,
      session_id: nil,
      source: s["source"]
    }
  end

  # OD-26 (06 §5.4.3): PII left in crash messages is masked for readers without pii:read
  defp mask(%{crashes: [_ | _] = crashes} = trace, true, target) do
    policy = Policy.for_env(target.env)
    %{trace | crashes: Enum.map(crashes, &%{&1 | message: PII.mask(&1.message, policy)})}
  end

  defp mask(trace, _mask?, _target), do: trace
end
