defmodule Ket.Ops.Obs.TraceQL do
  @moduledoc """
  Op `obs.traceql` (21 §5.3.2): TraceQL over the environment's spans. The Tempo and Jaeger APIs under `/obs/v1/`
  (`KetWeb.Obs`) make one call per request; REST, MCP and scripts call it directly.
  """

  alias Ket.Error
  alias Ket.Obs.{Settings, TraceQL}
  alias OpenApiSpex.Schema

  @kinds ~w(search metrics trace tags tag_values)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsTraceqlInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        kind: %Schema{
          type: :string,
          enum: ["search", "metrics", "trace", "tags", "tag_values"],
          description: "default search"
        },
        query: %Schema{
          type: :string,
          maxLength: 8192,
          description: "TraceQL (search, metrics; a filter narrowing tag_values)"
        },
        start: %Schema{type: :string, format: :"date-time", description: "default end - 1 h"},
        end: %Schema{type: :string, format: :"date-time", description: "default now"},
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 5000,
          description: "traces, default 20"
        },
        spss: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 1000,
          description: "spans per spanset, default 3"
        },
        full: %Schema{type: :boolean, description: "search: also every span of each trace"},
        step_s: %Schema{
          type: :number,
          minimum: 0.001,
          description: "metrics: bucket size, default ~ 1/100 of the range"
        },
        trace_id: %Schema{type: :string, description: "trace: 32 hex characters"},
        scope: %Schema{
          type: :string,
          enum: ["span", "resource", "intrinsic"],
          description: "tags: one scope (default all)"
        },
        tag: %Schema{
          type: :string,
          maxLength: 512,
          description: "tag_values: resource.service.name, span.http.method, .x, name, status, …"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @span %Schema{
      type: :object,
      properties: %{
        span_id: %Schema{type: :string},
        name: %Schema{type: :string},
        service: %Schema{type: :string},
        start_ns: %Schema{type: :string, description: "unix nanoseconds"},
        duration_ns: %Schema{type: :integer},
        attributes: %Schema{type: :object, description: "the select()ed fields"}
      }
    }

    OpenApiSpex.schema(%{
      title: "ObsTraceqlOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        traces: %Schema{
          type: :array,
          nullable: true,
          description: "search: newest first",
          items: %Schema{
            type: :object,
            properties: %{
              trace_id: %Schema{type: :string},
              root_service: %Schema{type: :string},
              root_name: %Schema{type: :string},
              start_ns: %Schema{type: :string},
              duration_ms: %Schema{type: :integer},
              span_count: %Schema{type: :integer},
              spansets: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    matched: %Schema{type: :integer},
                    attributes: %Schema{type: :object, description: "aggregates and by() values"},
                    spans: %Schema{type: :array, items: @span}
                  }
                }
              },
              spans: %Schema{
                type: :array,
                items: %Schema{type: :object},
                description:
                  "with full: every span (otel_traces.get span fields, start_ns absolute)"
              }
            }
          }
        },
        inspected: %Schema{
          type: :integer,
          nullable: true,
          description: "search: candidate traces"
        },
        series: %Schema{
          type: :array,
          nullable: true,
          description: "metrics",
          items: %Schema{
            type: :object,
            properties: %{
              labels: %Schema{type: :object},
              points: %Schema{
                type: :array,
                items: %Schema{type: :array, items: %Schema{type: :number}},
                description: "[unix ms, value]; durations in seconds"
              }
            }
          }
        },
        step_ms: %Schema{type: :integer, nullable: true},
        truncated: %Schema{type: :boolean, nullable: true},
        trace: %Schema{
          type: :object,
          nullable: true,
          description: "trace: its spans in start order",
          properties: %{
            trace_id: %Schema{type: :string},
            spans: %Schema{type: :array, items: %Schema{type: :object}}
          }
        },
        tags: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{
            type: :object,
            properties: %{
              scope: %Schema{type: :string},
              tags: %Schema{type: :array, items: %Schema{type: :string}}
            }
          }
        },
        values: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{
            type: :object,
            properties: %{type: %Schema{type: :string}, value: %Schema{type: :string}}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "obs.traceql",
    summary: "Query traces with TraceQL",
    description: """
    Runs TraceQL over the environment's OpenTelemetry spans (pushed, SDK and Ket request traces). kind search
    (default): traces matching query, newest first, each with root service and name, start, duration and its
    spansets (matched count, first spss spans, aggregates). Supported: { } filters with &&, ||, !, intrinsics name,
    status, statusMessage, kind, duration, rootName, rootServiceName, traceDuration, span:id, trace:id, span./
    resource./unscoped attributes, = != > >= < <= =~ !~, != nil; spanset && || and > >> < << ~; | count(),
    avg/min/max/sum(field) compared to a value, select(), by(). kind metrics: { … } | rate(), count_over_time(),
    quantile_over_time(duration, .5, …), histogram_over_time(duration), min/max/avg/sum_over_time(field), each with
    by(…). kind trace (trace_id), tags (scope), tag_values (tag). Anything else is invalid_input naming it.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/traceql"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "{ resource.service.name = \"checkout\" && status = error } | count() > 0",
          limit: 20
        },
        output: %{
          kind: "search",
          inspected: 1,
          traces: [
            %{
              trace_id: "5b8efff798038103d269b633813fc60c",
              root_service: "checkout",
              root_name: "POST /cart/checkout",
              start_ns: "1793491200000000000",
              duration_ms: 250,
              span_count: 3,
              spansets: [
                %{
                  matched: 1,
                  attributes: %{"count()" => 1},
                  spans: [
                    %{
                      span_id: "eee19b7ec3c1b175",
                      name: "charge card",
                      service: "checkout",
                      start_ns: "1793491200010000000",
                      duration_ns: 190_000_000,
                      attributes: %{}
                    }
                  ]
                }
              ]
            }
          ]
        },
        note: "traces of checkout with an error span"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "metrics",
          query: "{ status = error } | rate() by (resource.service.name)",
          start: "2026-11-20T10:00:00Z",
          end: "2026-11-20T11:00:00Z",
          step_s: 60
        },
        output: %{
          kind: "metrics",
          step_ms: 60_000,
          truncated: false,
          series: [
            %{
              labels: %{"resource.service.name" => "checkout"},
              points: [[1_795_168_800_000, 0.05]]
            }
          ]
        },
        note: "error spans per second by service"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env
    settings = Settings.of(env)
    kind = input.kind || "search"
    to = input.end || DateTime.utc_now()
    from = input.start || DateTime.add(to, -3600, :second)
    mask? = not Ket.Authz.can?(actor, "pii:read", opts[:target])

    q_opts =
      Keyword.take(opts, [:conn, :database]) ++
        [
          mask_pii: mask?,
          masked_keys: if(mask?, do: opts[:mask_pii] || MapSet.new(), else: MapSet.new()),
          timeout: settings["timeout_s"] * 1000
        ]

    with true <- kind in @kinds || {:error, Error.new(:invalid_input, "unknown kind")},
         :ok <- Ket.Obs.Access.range(settings, from, to) do
      run(kind, env.id, input, %{window: %{from: from, to: to}, settings: settings}, q_opts)
    end
  end

  defp run("search", env_id, input, ctx, q_opts) do
    params = %{
      window: ctx.window,
      limit: min(input.limit || 20, ctx.settings["max_traces"]),
      spss: input.spss || 3,
      full: input.full == true
    }

    with {:ok, query} <- need(input.query, "query"),
         {:ok, res} <- TraceQL.search(env_id, query, params, q_opts) do
      {:ok,
       %{kind: "search", traces: Enum.map(res.traces, &trace_out/1), inspected: res.inspected}}
    end
  end

  defp run("metrics", env_id, input, ctx, q_opts) do
    params = %{
      window: ctx.window,
      step_ms: input.step_s && max(round(input.step_s * 1000), 1),
      max_series: ctx.settings["max_series"],
      max_points: ctx.settings["max_points"]
    }

    with {:ok, query} <- need(input.query, "query"),
         {:ok, res} <- TraceQL.metrics(env_id, query, params, q_opts) do
      {:ok,
       %{
         kind: "metrics",
         step_ms: res.step_ms,
         truncated: res.truncated,
         series:
           Enum.map(res.series, fn s ->
             %{labels: Map.new(s.labels), points: Enum.map(s.points, &Tuple.to_list/1)}
           end)
       }}
    end
  end

  defp run("trace", env_id, input, _ctx, q_opts) do
    window = %{from: input.start, to: input.end}

    with {:ok, tid} <- need(input.trace_id, "trace_id"),
         {:ok, t} <- TraceQL.trace(env_id, tid, window, q_opts) do
      {:ok,
       %{kind: "trace", trace: %{trace_id: t.trace_id, spans: Enum.map(t.spans, &full_span/1)}}}
    end
  end

  defp run("tags", env_id, input, ctx, q_opts) do
    with {:ok, tags} <- TraceQL.tags(env_id, input.scope, ctx.window, q_opts),
         do: {:ok, %{kind: "tags", tags: tags}}
  end

  defp run("tag_values", env_id, input, ctx, q_opts) do
    with {:ok, tag} <- need(input.tag, "tag"),
         {:ok, values} <-
           TraceQL.tag_values(env_id, tag, %{window: ctx.window, q: input.query}, q_opts),
         do: {:ok, %{kind: "tag_values", values: values}}
  end

  defp need(v, _name) when is_binary(v) and v != "", do: {:ok, v}
  defp need(_v, name), do: {:error, Error.new(:invalid_input, "#{name} is required")}

  defp trace_out(t) do
    out = %{
      t
      | start_ns: Integer.to_string(t.start_ns),
        spansets:
          Enum.map(t.spansets, fn set ->
            %{set | spans: Enum.map(set.spans, &%{&1 | start_ns: Integer.to_string(&1.start_ns)})}
          end)
    }

    if Map.has_key?(t, :spans), do: %{out | spans: Enum.map(t.spans, &full_span/1)}, else: out
  end

  @doc false
  # a `Ket.Otel.Read` span with its absolute start as a string (nanoseconds pass 2^53)
  def full_span(s), do: %{s | start_ns: Integer.to_string(s.start_ns)}
end
