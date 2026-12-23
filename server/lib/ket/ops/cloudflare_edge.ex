defmodule Ket.Ops.CloudflareEdge.Schemas do
  @moduledoc false
  # `cloudflare_edge.*` (28 §14, §21, #583): the input, the run and the examples both Ops share
  alias Ket.Cloudflare.Edge
  alias Ket.Ops.RailwayEdge.Schemas, as: EdgeSchemas
  alias Ket.Ops.RequestTraces.{Shared, Trace}
  alias OpenApiSpex.Schema

  @ray "8f3a1c2d4e5f6071"

  def props(scope_key, scope_desc),
    do: %{
      scope_key => %Schema{type: :string, description: scope_desc},
      id: %Schema{
        type: :string,
        maxLength: 128,
        description: "a ray id (`cf-ray`, with or without the data center) or Ket's `req_...`"
      },
      from: %Schema{
        type: :string,
        format: :"date-time",
        description: "for a ray id without an HTTP row: default 24 hours ago"
      },
      to: %Schema{type: :string, format: :"date-time"}
    }

  def output(title), do: Map.merge(EdgeSchemas.edge(), %{title: title, nullable: false})

  def run(actor, env_id, input, opts) do
    o =
      Keyword.take(opts, [:conn]) ++
        [
          mask_pii: Trace.mask?(actor, opts[:target]),
          from: Shared.dt(input.from),
          to: Shared.dt(input.to)
        ]

    Edge.http_log(env_id, input.id, o)
  end

  def ray, do: @ray

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          source: "cloudflare",
          available: true,
          http_log: log(),
          spans_imported: 0,
          fetched_at: nil,
          console_url:
            "https://dash.cloudflare.com/?to=/:account/workers-and-pages/observability",
          security: [],
          worker: %{script: "checkout-api", outcome: "ok", cpu_ms: 7.4, wall_ms: 4291}
        },
        extra
      )

  def blocked,
    do:
      example(%{
        http_log:
          Map.merge(log(), %{
            request_id: nil,
            status: 403,
            total_ms: 3.0,
            upstream_ms: 0.0,
            edge_only: true,
            cloudflare:
              Map.merge(facts(), %{
                origin_status: nil,
                cache_status: nil,
                security_action: "block",
                security_rule: "Block scanners",
                security_rule_id: "874a3e315c344b0281ab8f2f3a1d90bb",
                worker_script: nil,
                worker_status: nil,
                worker_cpu_ms: nil,
                worker_wall_ms: nil
              })
          }),
        console_url:
          "https://dash.cloudflare.com/?to=/:account/example.com/security/analytics/events",
        security: [
          %{
            ts: "2026-12-10T10:12:07.731Z",
            action: "block",
            source: "firewallCustom",
            rule_id: "874a3e315c344b0281ab8f2f3a1d90bb",
            rule: "Block scanners"
          }
        ],
        worker: nil
      })

  defp log,
    do:
      Map.merge(EdgeSchemas.http_log_example(), %{
        edge_request_id: @ray,
        edge_kind: "cloudflare",
        service_id: nil,
        deployment_id: nil,
        replica_id: nil,
        edge_region: "FRA",
        upstream_address: "203.0.113.7",
        upstream_proto: nil,
        downstream_proto: "HTTP/2",
        cloudflare: facts()
      })

  defp facts,
    do: %{
      zone: "example.com",
      parent_ray_id: nil,
      cache_status: "dynamic",
      origin_status: 200,
      ttfb_ms: 655,
      tls_protocol: "TLSv1.3",
      security_action: nil,
      security_source: nil,
      security_rule: nil,
      security_rule_id: nil,
      worker_script: "checkout-api",
      worker_status: "ok",
      worker_subrequest: false,
      worker_cpu_ms: 7.4,
      worker_wall_ms: 4291.0
    }
end

defmodule Ket.Ops.CloudflareEdge.HttpLog do
  @moduledoc "Op `cloudflare_edge.http_log` (28 §14, §21)."
  alias Ket.Ops.CloudflareEdge.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareEdge.Schemas

    OpenApiSpex.schema(%{
      title: "CloudflareEdgeHttpLogInput",
      type: :object,
      properties: Schemas.props(:env_id, "Environment id (`env_...`)"),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareEdge.Schemas
    OpenApiSpex.schema(Schemas.output("CloudflareEdgeHttpLogOutput"))
  end

  use Ket.Op,
    name: "cloudflare_edge.http_log",
    summary: "Get Cloudflare's side of a request",
    description: """
    What Cloudflare did with one request, by its ray id (the CF-Ray header, with or without -FRA) or Ket's req_ id: in
    http_log the status the client got, time at the edge and at the origin, data center (edge_region), bytes and, under
    cloudflare, the cache status, origin status, TLS, security action and rule and the Worker; security lists the
    firewall events of the ray id and worker is the Worker's run (script, outcome, CPU and wall time). Requests
    Cloudflare answered without Ket (a WAF block, a 52x) are found by ray id with edge_only true. The rows come from
    Logpush jobs (http_requests, firewall_events, workers_trace_events) or Worker traces: available false means no HTTP
    row arrived. List such requests with railway_edge.list and edge_kind cloudflare. IP and user agent need pii:read.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/edge/:id"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: Schemas.ray() <> "-FRA"},
        output: Schemas.example(),
        note: "a kept request that went through a Worker"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: Schemas.ray()},
        output: Schemas.blocked(),
        note: "a request a WAF rule blocked: Ket never saw it"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Schemas.run(actor, opts[:target].env_id, input, opts)
end

defmodule Ket.Ops.CloudflareEdge.HttpLogInstance do
  @moduledoc "Op `cloudflare_edge.http_log_instance` (28 §14, #584): a request that named no environment."
  alias Ket.Ops.CloudflareEdge.Schemas
  alias Ket.Traces.Store

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareEdge.Schemas

    OpenApiSpex.schema(%{
      title: "CloudflareEdgeHttpLogInstanceInput",
      type: :object,
      properties: Schemas.props(:org_id, "Organization id (`org_...`)"),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.CloudflareEdge.Schemas
    OpenApiSpex.schema(Schemas.output("CloudflareEdgeHttpLogInstanceOutput"))
  end

  use Ket.Op,
    name: "cloudflare_edge.http_log_instance",
    summary: "Get Cloudflare's side of an env-less request",
    description: """
    What Cloudflare did with one request to Ket that named no environment (a login, the dashboard), by ray id or
    Ket's req_ id, with the output of cloudflare_edge.http_log. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/cloudflare/edge/:id"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    pii_output: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: Schemas.ray()},
        output: Schemas.example(),
        note: "a kept env-less request behind Cloudflare"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Schemas.run(actor, Store.instance_env(), input, opts)
end
