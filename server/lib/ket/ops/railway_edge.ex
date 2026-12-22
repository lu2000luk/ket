defmodule Ket.Ops.RailwayEdge.Schemas do
  @moduledoc false
  # the edge of a request (27 §10, §11.1, 28 §14, #567, #583): `cloudflare_edge.*` too; `railway_edge.http_log` and the `edge` field of `request_traces.get`
  alias Ket.Railway.Edge
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}
  @nnum %Schema{type: :number, nullable: true}

  def http_log,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "the edge's HTTP log of the request",
      properties: %{
        edge_request_id: %Schema{
          type: :string,
          description: "Railway's request id, or Cloudflare's ray id without the data center"
        },
        edge_kind: %Schema{type: :string, enum: ["railway", "cloudflare"]},
        cloudflare: cloudflare(),
        request_id: %Schema{
          type: :string,
          nullable: true,
          description: "Ket's `req_` (null: edge only)"
        },
        ts: %Schema{type: :string, format: :"date-time"},
        service_id: @nstr,
        deployment_id: @nstr,
        replica_id: @nstr,
        method: %Schema{type: :string},
        path: %Schema{type: :string, description: "query string stripped"},
        host: @nstr,
        status: %Schema{type: :integer, description: "the status the client got from the edge"},
        total_ms: %Schema{type: :number, description: "total time at the edge"},
        upstream_ms: %Schema{type: :number, description: "time upstream (Ket)"},
        edge_region: %Schema{
          @nstr
          | description: "Railway's region, or Cloudflare's data center (FRA)"
        },
        upstream_address: @nstr,
        upstream_proto: @nstr,
        downstream_proto: @nstr,
        upstream_errors: @nstr,
        response_details: @nstr,
        ip: %Schema{
          type: :string,
          nullable: true,
          description: "per the env's ip_mode; null without pii:read"
        },
        user_agent: @nstr,
        rx_bytes: %Schema{type: :integer},
        tx_bytes: %Schema{type: :integer},
        edge_only: %Schema{type: :boolean, description: "Ket never saw the request"}
      }
    }

  defp cloudflare,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "what only Cloudflare says (null on Railway)",
      properties: %{
        zone: @nstr,
        parent_ray_id: %Schema{
          @nstr
          | description: "the ray id of the request whose Worker made this one"
        },
        cache_status: %Schema{@nstr | description: "hit, miss, dynamic, bypass, ..."},
        origin_status: %Schema{
          type: :integer,
          nullable: true,
          description: "what the origin answered (null: no answer, or not asked)"
        },
        ttfb_ms: @nnum,
        tls_protocol: @nstr,
        security_action: %Schema{@nstr | description: "block, managedChallenge, log, ..."},
        security_source: @nstr,
        security_rule: @nstr,
        security_rule_id: @nstr,
        worker_script: @nstr,
        worker_status: @nstr,
        worker_subrequest: %Schema{type: :boolean, description: "a Worker made the request"},
        worker_cpu_ms: @nnum,
        worker_wall_ms: @nnum
      }
    }

  def edge,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "the edge the request came through (null: none)",
      properties: %{
        source: %Schema{type: :string, enum: ["railway", "cloudflare"]},
        available: %Schema{
          type: :boolean,
          description:
            "false: no HTTP log (Railway: not indexed yet or past its retention; Cloudflare: no Logpush row arrived)"
        },
        http_log: http_log(),
        spans_imported: %Schema{type: :integer, description: "edge spans imported by this call"},
        fetched_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "set when this call fetched the log from Railway"
        },
        console_url: %Schema{
          type: :string,
          nullable: true,
          description:
            "the service in Railway's dashboard, or the page of Cloudflare's to look at"
        },
        security: %Schema{
          type: :array,
          description: "Cloudflare only: the firewall events of the ray id, newest first",
          items: %Schema{
            type: :object,
            properties: %{
              ts: %Schema{type: :string, format: :"date-time"},
              action: %Schema{type: :string},
              source: @nstr,
              rule_id: @nstr,
              rule: @nstr
            }
          }
        },
        worker: %Schema{
          type: :object,
          nullable: true,
          description: "Cloudflare only: the Worker's run",
          properties: %{
            script: @nstr,
            outcome: %Schema{@nstr | description: "ok, exception, exceededCpu, canceled, ..."},
            cpu_ms: @nnum,
            wall_ms: @nnum
          }
        }
      }
    }

  def http_log_example,
    do: %{
      edge_request_id: "Rk3xvBq2SmyQ0aZ1L5cJtw",
      edge_kind: "railway",
      cloudflare: nil,
      request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
      ts: "2026-11-30T10:12:07.731Z",
      service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
      deployment_id: "9b8c7d6e-5f40-4a1b-9c2d-3e4f5a6b7c8d",
      replica_id: "4f6a0b1c-2d3e-4f50-8a1b-2c3d4e5f6a7b",
      method: "POST",
      path: "/ai/v1/chat/completions",
      host: "ket.example.com",
      status: 200,
      total_ms: 4221.0,
      upstream_ms: 4214.0,
      edge_region: "us-west2",
      upstream_address: "[fd12:3456::7]:8080",
      upstream_proto: "HTTP/1.1",
      downstream_proto: "HTTP/2.0",
      upstream_errors: nil,
      response_details: nil,
      ip: nil,
      user_agent: "openai-node/4.77.0",
      rx_bytes: 1_830,
      tx_bytes: 9_412,
      edge_only: false
    }

  def edge_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          source: "railway",
          available: true,
          http_log: http_log_example(),
          spans_imported: 0,
          fetched_at: nil,
          console_url:
            "https://railway.com/project/8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10/service/5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6?environmentId=c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
        },
        extra
      )

  def settings,
    do: %{
      edge_sync: %Schema{
        type: :string,
        enum: Edge.modes(),
        description:
          "off; kept: the edge logs of kept requests; errors (default): also every 5xx at the edge (edge-only " <>
            "rows for requests Ket never saw); all: every HTTP log (volume)"
      },
      edge_spans: %Schema{
        type: :boolean,
        description:
          "import Railway's edge and service spans of kept requests when Railway tracing is on"
      },
      edge_all_max_per_s: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 500,
        description: "all mode: logs per second of a sync window kept at most (default 500)"
      }
    }

  def settings_output,
    do: %{
      title: "RailwayEdgeSettings",
      type: :object,
      properties:
        Map.put(settings(), :last_sync, %Schema{
          type: :object,
          nullable: true,
          properties: %{
            at: %Schema{type: :string, format: :"date-time"},
            stored: %Schema{type: :integer, description: "HTTP logs stored by the last run"},
            edge_only: %Schema{type: :integer, description: "of them, edge-only rows"},
            spans_imported: %Schema{type: :integer},
            sampled: %Schema{type: :boolean, description: "all mode: the window passed the cap"},
            tracing: %Schema{
              type: :boolean,
              nullable: true,
              description: "Railway tracing records edge spans of Ket's service"
            }
          }
        })
    }

  def settings_view(i),
    do:
      i.config
      |> Edge.settings()
      |> Map.put(:last_sync, Edge.last_sync(i))

  def settings_example(over \\ %{}),
    do:
      Map.merge(
        %{
          edge_sync: "errors",
          edge_spans: true,
          edge_all_max_per_s: 500,
          last_sync: %{
            at: "2026-12-10T10:00:00Z",
            stored: 42,
            edge_only: 3,
            spans_imported: 12,
            sampled: false,
            tracing: true
          }
        },
        over
      )
end

defmodule Ket.Ops.RailwayEdge.HttpLog do
  @moduledoc "Op `railway_edge.http_log` (27 §10.2, §17)."
  alias Ket.Ops.RailwayEdge.Schemas
  alias Ket.Ops.RequestTraces.{Shared, Trace}
  alias Ket.Railway.Edge

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayEdgeHttpLogInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{
          type: :string,
          maxLength: 128,
          description: "the edge's request id (X-Railway-Request-Id) or Ket's `req_...`"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "for an edge id: default 24 hours ago"
        },
        to: %Schema{type: :string, format: :"date-time"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.Schemas

    OpenApiSpex.schema(
      Map.merge(Schemas.edge(), %{title: "RailwayEdgeHttpLogOutput", nullable: false})
    )
  end

  use Ket.Op,
    name: "railway_edge.http_log",
    summary: "Get Railway's HTTP log of a request",
    description: """
    Railway's edge HTTP log of one request, by the edge's request id (X-Railway-Request-Id) or Ket's req_ id: the
    status the client got from the edge, total time at the edge vs upstream, edge region, replica, deployment,
    upstream address and errors, protocols and bytes. A kept request whose log is not stored yet is fetched from
    Railway once (a miss is not asked again for a minute); edge-only requests (5xx Ket never saw) are found by their
    edge id. available false: not indexed yet or past Railway's log retention. IP and user agent need pii:read.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/railway/edge/:id"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz"},
        output: Schemas.edge_example(),
        note: "the edge's view of a kept request"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "Xq1Lz9TpRmKc2bN7wE4dYg"},
        output:
          Schemas.edge_example(%{
            http_log:
              Map.merge(Schemas.http_log_example(), %{
                edge_request_id: "Xq1Lz9TpRmKc2bN7wE4dYg",
                request_id: nil,
                status: 502,
                upstream_ms: 0.0,
                total_ms: 31.0,
                upstream_errors: "connection refused",
                edge_only: true
              })
          }),
        note: "a 502 during a deploy that never reached Ket"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    o =
      Keyword.take(opts, [:conn, :sink, :install]) ++
        [
          mask_pii: Trace.mask?(actor, target),
          from: Shared.dt(input.from),
          to: Shared.dt(input.to)
        ]

    Edge.http_log(target.env_id, input.id, o)
  end
end

defmodule Ket.Ops.RailwayEdge.SettingsGet do
  @moduledoc "Op `railway_edge_settings.get` (27 §10.2, §17)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Ops.RailwayEdge.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    OpenApiSpex.schema(S.input("RailwayEdgeSettingsGetInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.Schemas
    OpenApiSpex.schema(Map.put(Schemas.settings_output(), :title, "RailwayEdgeSettingsGetOutput"))
  end

  use Ket.Op,
    name: "railway_edge_settings.get",
    summary: "Get a Railway install's edge sync settings",
    description: """
    How a railway install reads Railway's edge HTTP logs each minute: edge_sync (off; kept: logs of kept requests;
    errors, the default: also every 5xx at the edge, stored as edge-only rows when Ket never saw the request; all:
    every log, capped by edge_all_max_per_s), edge_spans (import Railway's edge spans when Railway tracing is on),
    and the last run: logs stored, edge-only rows, spans imported, whether the window was cut, tracing state.
    """,
    permission: "analytics:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/railway/edge"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway"},
        output: Schemas.settings_example(),
        note: "the default mode"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- S.install(opts, input.id), do: {:ok, Schemas.settings_view(i)}
  end
end

defmodule Ket.Ops.RailwayEdge.SettingsUpdate do
  @moduledoc "Op `railway_edge_settings.update` (27 §10.2, §17)."
  alias Ket.Ops.Railway.MetricsSchemas, as: S
  alias Ket.Ops.RailwayEdge.Schemas
  alias Ket.Railway.Edge

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MetricsSchemas, as: S
    alias Ket.Ops.RailwayEdge.Schemas
    OpenApiSpex.schema(S.input("RailwayEdgeSettingsUpdateInput", Schemas.settings()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.Schemas

    OpenApiSpex.schema(
      Map.put(Schemas.settings_output(), :title, "RailwayEdgeSettingsUpdateOutput")
    )
  end

  use Ket.Op,
    name: "railway_edge_settings.update",
    summary: "Change a Railway install's edge sync settings",
    description: """
    Changes how a railway install reads Railway's edge HTTP logs: edge_sync off, kept, errors (default) or all (every
    log of Ket's service and the tracked public services: high volume, capped by edge_all_max_per_s), edge_spans,
    edge_all_max_per_s (1..500). Absent fields keep their value. The next minute's sync uses them; stored rows stay
    until their retention.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/integrations/:id/railway/edge"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "railway", edge_sync: "kept"},
        output: Schemas.settings_example(%{edge_sync: "kept"}),
        note: "only the logs of kept requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.take(input, [:edge_sync, :edge_spans, :edge_all_max_per_s])

    with {:ok, i} <- S.install(opts, input.id),
         {:ok, i, changes} <- Edge.update_settings(i, attrs) do
      {:ok, Schemas.settings_view(i), changes}
    end
  end
end

defmodule Ket.Ops.RailwayEdge.ListSchemas do
  @moduledoc false
  # the inputs and output of railway_edge.list and railway_edge.list_instance (27 §11.2, #568)
  alias Ket.Ops.Page
  alias Ket.Ops.RailwayEdge.Schemas
  alias Ket.Ops.RequestTraces.{Shared, Trace}
  alias Ket.Railway.EdgeList
  alias OpenApiSpex.Schema

  def props(scope_key, scope_desc),
    do:
      Map.merge(
        %{
          scope_key => %Schema{type: :string, description: scope_desc},
          from: %Schema{type: :string, format: :"date-time", description: "default 24 hours ago"},
          to: %Schema{type: :string, format: :"date-time"},
          edge_only: %Schema{
            type: :boolean,
            description: "true: only requests Ket never saw; false: only requests Ket kept"
          },
          status: %Schema{
            type: :integer,
            minimum: 100,
            maximum: 599,
            description: "the edge's status"
          },
          status_class: %Schema{
            type: :integer,
            minimum: 2,
            maximum: 5,
            description: "the edge's status class (5 = 5xx)"
          },
          edge_kind: %Schema{
            type: :string,
            enum: ["railway", "cloudflare"],
            description: "only this edge's logs (default both)"
          },
          edge_region: %Schema{
            type: :string,
            maxLength: 64,
            description: "a Railway region or a Cloudflare data center (FRA)"
          },
          replica_id: %Schema{type: :string, maxLength: 64},
          deployment_id: %Schema{type: :string, maxLength: 64},
          service_id: %Schema{type: :string, maxLength: 64, description: "a Railway service id"}
        },
        Page.input()
      )

  def output(title),
    do: %{
      title: title,
      type: :object,
      properties: %{logs: %Schema{type: :array, items: Schemas.http_log()}, next: Page.next()}
    }

  def edge_only_example,
    do:
      Map.merge(Schemas.http_log_example(), %{
        edge_request_id: "Xq1Lz9TpRmKc2bN7wE4dYg",
        request_id: nil,
        status: 502,
        upstream_ms: 0.0,
        total_ms: 31.0,
        upstream_errors: "connection refused",
        edge_only: true
      })

  def run(actor, env_id, input, opts) do
    mask = Trace.mask?(actor, opts[:target])

    filters =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :org_id])
      |> Map.update(:from, nil, &Shared.dt/1)
      |> Map.update(:to, nil, &Shared.dt/1)

    EdgeList.list(
      env_id,
      filters,
      Keyword.take(opts, [:conn]) ++ [mask_pii: mask]
    )
  end
end

defmodule Ket.Ops.RailwayEdge.List do
  @moduledoc "Op `railway_edge.list` (27 §11.2, #568)."
  alias Ket.Ops.RailwayEdge.{ListSchemas, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.ListSchemas

    OpenApiSpex.schema(%{
      title: "RailwayEdgeListInput",
      type: :object,
      properties: ListSchemas.props(:env_id, "Environment id (`env_...`)"),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.ListSchemas
    OpenApiSpex.schema(ListSchemas.output("RailwayEdgeListOutput"))
  end

  use Ket.Op,
    name: "railway_edge.list",
    summary: "List the edge HTTP logs of an environment",
    description: """
    Lists the edge HTTP logs stored for the environment, Railway's and Cloudflare's (edge_kind), newest first: the
    status the client got from the edge, total time at the edge vs upstream, edge region, replica, deployment, upstream
    errors, Cloudflare's cache, security and Worker facts, and edge_only for requests Ket never saw (502s during a
    deploy, connect errors, timeouts, WAF blocks) with no request trace. Default range: the last 24 hours (from/to).
    Filters: edge_kind, edge_only, status, status_class (5 = 5xx at the edge), edge_region, replica_id, deployment_id,
    service_id. Kept requests open with request_traces.get (request_id), edge-only ones with railway_edge.http_log or
    cloudflare_edge.http_log (edge_request_id). IP and user agent need pii:read. Paged with limit
    (default 50) and after.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/railway/edge"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", edge_only: true, limit: 2},
        output: %{logs: [ListSchemas.edge_only_example()], next: nil},
        note: "requests that failed at the edge and never reached the service"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status_class: 2, limit: 1},
        output: %{logs: [Schemas.http_log_example()], next: "MTc2NDQ5NzEyMzUxMjpSazN4"},
        note: "the newest 2xx at the edge"
      }
    ]

  @impl true
  def run(actor, input, opts), do: ListSchemas.run(actor, opts[:target].env_id, input, opts)
end

defmodule Ket.Ops.RailwayEdge.ListInstance do
  @moduledoc "Op `railway_edge.list_instance` (27 §11.2, #568): edge logs without an environment."
  alias Ket.Ops.RailwayEdge.ListSchemas
  alias Ket.Traces.Store

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.ListSchemas

    OpenApiSpex.schema(%{
      title: "RailwayEdgeListInstanceInput",
      type: :object,
      properties: ListSchemas.props(:org_id, "Organization id (`org_...`)"),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.ListSchemas
    OpenApiSpex.schema(ListSchemas.output("RailwayEdgeListInstanceOutput"))
  end

  use Ket.Op,
    name: "railway_edge.list_instance",
    summary: "List Railway's HTTP logs of Ket's own service",
    description: """
    Lists the Railway edge HTTP logs of requests to Ket's own service that named no environment: the edge-only
    requests Ket never saw (5xx at the edge during a deploy, connect errors, timeouts) and the edge logs of kept
    env-less requests, newest first, with the filters and fields of railway_edge.list (default range the last 24
    hours). Needs instance admin. Paged with limit and after.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/edge"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    pii_output: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", edge_only: true, limit: 1},
        output: %{logs: [ListSchemas.edge_only_example()], next: nil},
        note: "the newest request that failed at the edge"
      }
    ]

  @impl true
  def run(actor, input, opts), do: ListSchemas.run(actor, Store.instance_env(), input, opts)
end

defmodule Ket.Ops.RailwayEdge.HttpLogInstance do
  @moduledoc "Op `railway_edge.http_log_instance` (27 §11.2, #568)."
  alias Ket.Ops.RailwayEdge.{ListSchemas, Schemas}
  alias Ket.Ops.RequestTraces.{Shared, Trace}
  alias Ket.Railway.Edge
  alias Ket.Traces.Store

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayEdgeHttpLogInstanceInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Organization id (`org_...`)"},
        id: %Schema{
          type: :string,
          maxLength: 128,
          description: "the edge's request id (X-Railway-Request-Id) or Ket's `req_...`"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "for an edge id: default 24 hours ago"
        },
        to: %Schema{type: :string, format: :"date-time"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.RailwayEdge.Schemas

    OpenApiSpex.schema(
      Map.merge(Schemas.edge(), %{title: "RailwayEdgeHttpLogInstanceOutput", nullable: false})
    )
  end

  use Ket.Op,
    name: "railway_edge.http_log_instance",
    summary: "Get Railway's HTTP log of an env-less request",
    description: """
    Railway's edge HTTP log of one request to Ket's own service that named no environment, by the edge's request
    id or Ket's req_ id, with the output of railway_edge.http_log: edge status, time at the edge vs upstream,
    region, replica, upstream errors; edge-only requests (5xx Ket never saw) are found by their edge id. Needs
    instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/edge/:id"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    pii_output: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "Xq1Lz9TpRmKc2bN7wE4dYg"},
        output: Schemas.edge_example(%{http_log: ListSchemas.edge_only_example()}),
        note: "a 502 during a deploy that never reached Ket"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    o =
      Keyword.take(opts, [:conn, :sink, :install]) ++
        [
          mask_pii: Trace.mask?(actor, opts[:target]),
          from: Shared.dt(input.from),
          to: Shared.dt(input.to)
        ]

    Edge.http_log(Store.instance_env(), input.id, o)
  end
end
