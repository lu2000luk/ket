defmodule Ket.Ops.RequestTraces.Trace do
  @moduledoc "One kept request (13 §17.1 `request_traces`), the item of `request_traces.list` and `.get`."
  require OpenApiSpex
  alias Ket.Trace.Links, as: Registry
  alias Ket.Traces.Links
  alias OpenApiSpex.Schema

  @str %Schema{type: :string, nullable: true}
  @int %Schema{type: :integer}

  OpenApiSpex.schema(%{
    title: "RequestTrace",
    type: :object,
    properties: %{
      request_id: %Schema{
        type: :string,
        description: "`req_...` (an AI request's `air_` id has the same value)"
      },
      env_id: %Schema{type: :string, nullable: true, description: "null for env-less requests"},
      ts: %Schema{type: :string, format: :"date-time", description: "request start"},
      trace_id: %Schema{
        type: :string,
        description: "32 hex; the caller's when it sent a traceparent"
      },
      root_span_id: %Schema{type: :string},
      client_request_id: %Schema{@str | description: "the client's x-request-id"},
      type: %Schema{
        type: :string,
        description: "ingest, flags, ofrep, computed, ai, api, mcp, git, otlp, ..."
      },
      route: %Schema{type: :string},
      method: %Schema{type: :string},
      op: %Schema{@str | description: "Op name of an API or MCP call"},
      listener: %Schema{type: :string},
      status: @int,
      error_code: @str,
      duration_us: %Schema{type: :integer, description: "start to the last byte to the client"},
      ttfb_us: %Schema{type: :integer, description: "start to the first byte"},
      post_us: %Schema{type: :integer, description: "work after the response"},
      bytes_in: @int,
      bytes_out: @int,
      ip: %Schema{@str | description: "per the env's ip_mode; null without pii:read"},
      country: @str,
      region: @str,
      city: @str,
      asn: %Schema{type: :integer, nullable: true},
      user_agent: @str,
      user_id: %Schema{@str | description: "`usr_...` the request named"},
      distinct_id: %Schema{@str | description: "the app's user id; null without pii:read"},
      key_id: @str,
      member_id: @str,
      ai_request_id: %Schema{@str | description: "`air_...`; null without ai:read"},
      model: @str,
      alias: @str,
      provider: @str,
      ai_cache: @str,
      script_ids: %Schema{type: :array, items: %Schema{type: :string}},
      invocation_ids: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "`inv_...` on the request path; empty without scripts:read"
      },
      cache_hits: %Schema{type: :array, items: %Schema{type: :string}},
      link_kinds: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description:
          "kinds of linked records the caller may open (ai_request, script_invocation, crash, ...)"
      },
      span_count: @int,
      error_count: @int,
      keep_reason: %Schema{
        type: :string,
        description: "forced, error, slow or sampled (13 §16.4)"
      },
      partial: %Schema{type: :boolean, description: "root span only (not recorded in full)"},
      node: %Schema{type: :string},
      ket_version: %Schema{type: :string},
      retention_days: @int,
      source: %Schema{
        type: :string,
        enum: ~w(dashboard scripts custom_route ai_proxy other),
        description:
          "who sent it: the dashboard, a script, a script's HTTP route, the AI proxy or other"
      },
      edge_kind: %Schema{@str | description: "railway or cloudflare: the edge it came through"},
      edge_request_id: %Schema{
        @str
        | description: "the edge's request id (X-Railway-Request-Id, or Cloudflare's CF-Ray)"
      },
      edge_region: %Schema{
        @str
        | description: "the edge's region (X-Railway-Edge, or Cloudflare's data center)"
      },
      edge_queue_us: %Schema{
        type: :integer,
        nullable: true,
        description:
          "time between the edge and Ket's start (X-Request-Start); null without an edge"
      },
      replica_id: %Schema{@str | description: "the Railway replica that served it"},
      replica_region: %Schema{@str | description: "that replica's region"},
      deployment_id: %Schema{@str | description: "that replica's Railway deployment"},
      client_traced: %Schema{
        type: :boolean,
        description: "the caller sent a valid traceparent (its trace id is trace_id)"
      },
      client_sampled: %Schema{type: :boolean, description: "that traceparent's sampled flag"}
    }
  })

  @doc false
  # the API shape of a `Ket.Traces.Read` row for `actor` on `target` (links and record ids it may not open dropped)
  def view(row, allowed) do
    kinds =
      row.links
      |> Enum.map(&(&1 |> String.split(":", parts: 2) |> hd()))
      |> Enum.uniq()
      |> Enum.filter(&allowed.(&1))

    row
    |> Map.drop([:links])
    |> Map.put(:link_kinds, kinds)
    |> Map.put(:ai_request_id, if(allowed.("ai_request"), do: row.ai_request_id))
    |> Map.put(
      :invocation_ids,
      if(allowed.("script_invocation"), do: row.invocation_ids, else: [])
    )
  end

  @doc false
  # an allow function for link kinds: one permission check per registered kind, no per-call state left behind
  def allow(actor, target) do
    allowed = Map.new(Registry.kinds(), &{&1, Links.allowed?(actor, target, &1)})
    &Map.get(allowed, &1, false)
  end

  @doc false
  def mask?(actor, target),
    do: actor.kind == :agent or not Ket.Authz.can?(actor, "pii:read", target)

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ts: "2026-11-30T10:12:03.512Z",
          trace_id: "0193a1b2c3d4e5f60718293a4b5c6d7e",
          root_span_id: "9f8e7d6c5b4a3921",
          client_request_id: nil,
          type: "ai",
          route: "/ai/v1/chat/completions",
          method: "POST",
          op: nil,
          listener: "public",
          status: 200,
          error_code: nil,
          duration_us: 4_212_000,
          ttfb_us: 612_000,
          post_us: 3_100,
          bytes_in: 1_830,
          bytes_out: 9_412,
          ip: nil,
          country: "IT",
          region: nil,
          city: nil,
          asn: nil,
          user_agent: "openai-node/4.77.0",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          distinct_id: nil,
          key_id: "key_01h455vb4pex5vsknk084sn02r",
          member_id: nil,
          ai_request_id: "air_01jf8x2m4kq7w3v9b5n6t0r1yz",
          model: "smart",
          alias: "smart",
          provider: "anthropic",
          ai_cache: "miss",
          script_ids: ["scr_01h455vb4pex5vsknk084sn02s"],
          invocation_ids: ["inv_01jf8x2m5c0d1e2f3g4h5j6k7m"],
          cache_hits: ["vault", "kex"],
          link_kinds: ["ai_request", "script_invocation"],
          span_count: 41,
          error_count: 0,
          keep_reason: "slow",
          partial: false,
          node: "ket@app-1",
          ket_version: "1.0.0",
          retention_days: 7,
          source: "ai_proxy",
          edge_kind: "railway",
          edge_request_id: "Rk3xvBq2SmyQ0aZ1L5cJtw",
          edge_region: "us-west2",
          edge_queue_us: 1_850,
          replica_id: "4f6a0b1c-2d3e-4f50-8a1b-2c3d4e5f6a7b",
          replica_region: "us-west2",
          deployment_id: "9b8c7d6e-5f40-4a1b-9c2d-3e4f5a6b7c8d",
          client_traced: false,
          client_sampled: false
        },
        extra
      )
end

defmodule Ket.Ops.RequestTraces.Span do
  @moduledoc "One span of a kept request (13 §14), in `request_traces.get`."
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RequestTraceSpan",
    type: :object,
    properties: %{
      span_id: %Schema{type: :string},
      parent_span_id: %Schema{type: :string, nullable: true},
      name: %Schema{type: :string, description: "e.g. ket.route, ai.route, script.invoke"},
      kind: %Schema{type: :string, enum: ~w(unspecified internal server client producer consumer)},
      status: %Schema{type: :string, enum: ["ok", "error"]},
      status_message: %Schema{type: :string, nullable: true},
      start_us: %Schema{type: :integer, description: "offset from the root's start"},
      duration_us: %Schema{type: :integer},
      cached: %Schema{type: :boolean, description: "the result came from a cache"},
      phase: %Schema{type: :string, enum: ["pre_response", "post_response"]},
      aggregate: %Schema{
        type: :object,
        nullable: true,
        description: "a hot loop recorded as one span",
        properties: %{
          count: %Schema{type: :integer},
          total_us: %Schema{type: :integer},
          max_us: %Schema{type: :integer}
        }
      },
      attributes: %Schema{type: :object, additionalProperties: true},
      events: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string},
            offset_us: %Schema{type: :integer},
            attributes: %Schema{type: :object, additionalProperties: true}
          }
        }
      },
      links: %Schema{
        type: :array,
        description: "OpenTelemetry span links (the linked record's own span)",
        items: %Schema{
          type: :object,
          properties: %{
            trace_id: %Schema{type: :string},
            span_id: %Schema{type: :string},
            attributes: %Schema{type: :object, additionalProperties: true}
          }
        }
      }
    }
  })

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          span_id: "9f8e7d6c5b4a3921",
          parent_span_id: nil,
          name: "POST /ai/v1/chat/completions",
          kind: "server",
          status: "ok",
          status_message: nil,
          start_us: 0,
          duration_us: 4_215_100,
          cached: false,
          phase: "pre_response",
          aggregate: nil,
          attributes: %{"http.response.status_code" => 200},
          events: [%{name: "first_byte", offset_us: 612_000, attributes: %{}}],
          links: []
        },
        extra
      )
end

defmodule Ket.Ops.RequestTraces.Shared do
  @moduledoc false
  # the list and get bodies shared by the env and instance Ops
  alias Ket.Cloudflare.Edge, as: CloudflareEdge
  alias Ket.Obs.{Federation, Query}
  alias Ket.Ops.Obs.Common, as: ObsCommon
  alias Ket.Ops.RequestTraces.Trace
  alias Ket.Railway.Edge
  alias Ket.Traces.{Links, Read}

  # the customer parent span is a nicety on the request detail: a slow vendor must not hold the page
  @customer_timeout 3000

  @doc false
  def list(actor, env_id, input, opts) do
    target = opts[:target]

    filters =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :org_id])
      |> Map.update(:from, nil, &dt/1)
      |> Map.update(:to, nil, &dt/1)

    with {:ok, %{requests: rows} = page} <-
           Read.list(env_id, filters, read_opts(actor, target, opts)) do
      allowed = Trace.allow(actor, target)
      {:ok, %{page | requests: Enum.map(rows, &Trace.view(&1, allowed))}}
    end
  end

  @doc false
  def get(actor, env_id, input, opts) do
    target = opts[:target]
    o = read_opts(actor, target, opts) ++ [from: dt(input.from), to: dt(input.to)]

    with {:ok, %{trace: row, spans: spans, invocations: invs}} <- Read.get(env_id, input.id, o) do
      allowed = Trace.allow(actor, target)

      # 27 §11.1: the edge's HTTP log, Railway's fetched once on demand when not stored; 28 §14: Cloudflare's
      edge =
        Edge.for_trace(env_id, row, spans, o ++ Keyword.take(opts, [:sink, :install])) ||
          CloudflareEdge.for_trace(env_id, row, spans, o)

      resolved =
        Links.resolve(
          actor,
          target,
          row.links,
          Enum.map(spans, &%{"attributes" => &1.attributes})
        )

      spans =
        spans
        |> Enum.zip_with(resolved.spans, &%{&1 | attributes: &2["attributes"]})
        |> Enum.map(fn s ->
          %{s | links: Enum.filter(s.links, &allowed.(&1.attributes["ket.link.kind"] || ""))}
        end)

      out = %{
        trace: Trace.view(row, allowed),
        links: resolved.links,
        spans: spans,
        invocations: if(allowed.("script_invocation"), do: invs, else: []),
        edge: edge,
        tree: if(input.format == "tree", do: tree(spans, edge)),
        customer_parent: customer_parent(actor, target, row, spans, opts)
      }

      {:ok, if(input.format == "tree", do: %{out | spans: []}, else: out)}
    end
  end

  defp read_opts(actor, target, opts),
    do: Keyword.take(opts, [:conn]) ++ [mask_pii: Trace.mask?(actor, target)]

  # 21 §4.5: a request that adopted a customer `traceparent` shows the customer's parent span, wherever it is stored
  # (Ket's own spans, a federated vendor or a peer); nil for instance requests and without an inbound parent
  defp customer_parent(_actor, %{env_id: nil}, _row, _spans, _opts), do: nil

  defp customer_parent(actor, target, row, spans, opts) do
    root = Enum.find(spans, &(&1.span_id == row.root_span_id))

    # a parent among the request's own spans (an edge or a Worker) is drawn there
    with %{parent_span_id: parent} when is_binary(parent) <- root,
         false <- Enum.any?(spans, &(&1.span_id == parent)),
         at = DateTime.to_unix(row.ts, :millisecond),
         root_ns = at * 1_000_000,
         {:ok, q} <-
           Query.new("trace_get", %{
             "trace_id" => row.trace_id,
             "from_ms" => max(at - 3_600_000, 0),
             "to_ms" => at + 3_600_000
           }),
         {:ok, fed} <-
           Federation.query(target, q,
             timeout_ms: @customer_timeout,
             mask: ObsCommon.mask(actor, target),
             read_opts:
               Keyword.take(opts, [:conn, :database]) ++ [mask_pii: Trace.mask?(actor, target)]
           ),
         %{} = s <- Enum.find(fed["result"]["spans"], &(&1["span_id"] == parent)) do
      %{
        span_id: s["span_id"],
        name: s["name"],
        service: s["service"],
        kind: s["kind"],
        status: s["status"],
        duration_us: div(s["duration_ns"] || 0, 1000),
        start_us: div((s["start_ns"] || root_ns) - root_ns, 1000),
        attributes: s["attributes"] || %{},
        source: s["source"]
      }
    else
      _ -> nil
    end
  end

  # 13 §18 `format: "tree"`: one line per span, indented by depth, for agents; the edge's line first (27 §11.1)
  defp tree(spans, edge) do
    children = Enum.group_by(spans, & &1.parent_span_id)
    ids = MapSet.new(spans, & &1.span_id)

    roots =
      Enum.filter(
        spans,
        &(&1.parent_span_id == nil or not MapSet.member?(ids, &1.parent_span_id))
      )

    (edge_line(edge) ++ Enum.flat_map(roots, &lines(&1, children, 0))) |> Enum.join("\n")
  end

  defp edge_line(%{http_log: %{} = l}) do
    cf = l.cloudflare || %{}
    why = l.upstream_errors || cf[:security_action]
    up = if why, do: " [" <> why <> "]", else: ""

    [
      "edge #{l.edge_region || "?"} #{l.status} #{ms(round(l.total_ms * 1000))} " <>
        "(upstream #{ms(round(l.upstream_ms * 1000))})" <> up
    ]
  end

  defp edge_line(_edge), do: []

  defp lines(s, children, depth) do
    marks =
      [
        s.status == "error" &&
          "error" <> if(s.status_message, do: ": " <> s.status_message, else: ""),
        s.cached && "cached",
        s.phase == "post_response" && "after response",
        s.aggregate && "x#{s.aggregate.count}",
        s.attributes["ket.link.kind"] &&
          "-> #{s.attributes["ket.link.kind"]} #{s.attributes["ket.link.id"]}"
      ]
      |> Enum.filter(&is_binary/1)

    line =
      String.duplicate("  ", depth) <>
        "#{s.name} #{ms(s.duration_us)} @#{ms(s.start_us)}" <>
        if(marks == [], do: "", else: " [" <> Enum.join(marks, ", ") <> "]")

    [line | Enum.flat_map(Map.get(children, s.span_id, []), &lines(&1, children, depth + 1))]
  end

  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 2) <> "ms"

  @doc false
  def dt(%DateTime{} = d), do: d

  def dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end

  def dt(_), do: nil
end

defmodule Ket.Ops.RequestTraces.Schemas do
  @moduledoc false
  # input properties and outputs shared by the env and instance Ops
  alias Ket.Ops.Page
  alias Ket.Ops.RailwayEdge.Schemas, as: EdgeSchemas
  alias Ket.Ops.RequestTraces.{Span, Trace}
  alias Ket.Trace.Links
  alias OpenApiSpex.Schema

  @doc false
  def list_props do
    Map.merge(
      %{
        from: %Schema{type: :string, format: :"date-time", description: "default 24 hours ago"},
        to: %Schema{type: :string, format: :"date-time", description: "exclusive, default now"},
        type: %Schema{type: :string, description: "ingest, flags, ai, api, mcp, ..."},
        route: %Schema{type: :string, description: "route template, e.g. /ai/v1/chat/completions"},
        method: %Schema{type: :string},
        op: %Schema{type: :string},
        status: %Schema{type: :integer},
        status_class: %Schema{type: :integer, minimum: 1, maximum: 5, description: "5 = 5xx"},
        min_duration_ms: %Schema{type: :number, minimum: 0},
        error_code: %Schema{type: :string},
        has_error: %Schema{type: :boolean, description: "5xx, a failed span or an error code"},
        model: %Schema{type: :string},
        provider: %Schema{type: :string},
        keep_reason: %Schema{type: :string, enum: ~w(forced error slow sampled)},
        user_id: %Schema{type: :string, description: "`usr_...`"},
        key_id: %Schema{type: :string, description: "`key_...`"},
        script_id: %Schema{type: :string, description: "`scr_...` that ran on the request path"},
        link_kind: %Schema{
          type: :string,
          enum: Links.kinds(),
          description: "has a linked record of this kind"
        },
        source: %Schema{
          type: :string,
          enum: ~w(dashboard scripts custom_route ai_proxy other),
          description: "who sent it (requests stored before sources were recorded count as other)"
        },
        edge_kind: %Schema{
          type: :string,
          description: "railway or cloudflare: came through that edge"
        },
        edge_request_id: %Schema{
          type: :string,
          description:
            "the edge's request id; a Cloudflare ray id with or without its data center"
        },
        edge_region: %Schema{
          type: :string,
          description: "the edge's region, e.g. us-west2, or a Cloudflare data center, e.g. FRA"
        },
        min_edge_queue_ms: %Schema{
          type: :number,
          minimum: 0,
          description: "waited at least this long between the edge and Ket"
        },
        replica_id: %Schema{type: :string, description: "the Railway replica that served it"},
        replica_region: %Schema{type: :string},
        deployment_id: %Schema{type: :string, description: "a Railway deployment id"}
      },
      Page.input()
    )
  end

  @doc false
  def get_props do
    %{
      id: %Schema{
        type: :string,
        maxLength: 128,
        description:
          "`req_...`, `air_...`, a 32-hex trace id, the client's x-request-id or the edge's request id"
      },
      from: %Schema{
        type: :string,
        format: :"date-time",
        description: "for a trace or client id: default 24 hours ago"
      },
      to: %Schema{type: :string, format: :"date-time"},
      format: %Schema{
        type: :string,
        enum: ["full", "tree"],
        description: "tree: a compact indented span tree in `tree` (spans left empty)"
      }
    }
  end

  @doc false
  def list_output, do: %Schema{type: :array, items: Trace}

  @doc false
  def get_output do
    %{
      trace: Trace,
      links: %Schema{
        type: :array,
        description: "linked records the caller may open, with their dashboard path",
        items: %Schema{
          type: :object,
          properties: %{
            kind: %Schema{type: :string},
            id: %Schema{type: :string},
            parent: %Schema{type: :string, nullable: true},
            href: %Schema{type: :string, nullable: true}
          }
        }
      },
      spans: %Schema{type: :array, items: Span},
      invocations: %Schema{
        type: :array,
        description: "script invocations naming the request: on its path and follow-up work",
        items: %Schema{
          type: :object,
          properties: %{
            inv_id: %Schema{type: :string},
            script_id: %Schema{type: :string},
            hook: %Schema{type: :string},
            hook_class: %Schema{type: :string},
            status: %Schema{type: :string},
            ts: %Schema{type: :string, format: :"date-time"},
            wall_us: %Schema{type: :integer},
            follow_up: %Schema{type: :boolean, description: "ran after the request (not sync)"}
          }
        }
      },
      edge: EdgeSchemas.edge(),
      tree: %Schema{type: :string, nullable: true},
      customer_parent: %Schema{
        type: :object,
        nullable: true,
        description:
          "the customer's span this request was called from (its traceparent), from Ket's spans or a " <>
            "federated source; null when the request had no inbound parent or no source has it",
        properties: %{
          span_id: %Schema{type: :string},
          name: %Schema{type: :string},
          service: %Schema{type: :string},
          kind: %Schema{type: :string},
          status: %Schema{type: :string},
          duration_us: %Schema{type: :integer},
          start_us: %Schema{
            type: :integer,
            description: "from the request's start (negative: before it)"
          },
          attributes: %Schema{type: :object},
          source: %Schema{type: :string, description: "local, a peer or an integration name"}
        }
      }
    }
  end

  @doc false
  def get_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          trace: Trace.example(),
          links: [
            %{
              kind: "ai_request",
              id: "air_01jf8x2m4kq7w3v9b5n6t0r1yz",
              parent: nil,
              href: "/ai/requests/air_01jf8x2m4kq7w3v9b5n6t0r1yz"
            }
          ],
          spans: [Span.example()],
          invocations: [],
          edge: EdgeSchemas.edge_example(),
          tree: nil,
          customer_parent: nil
        },
        extra
      )
end

defmodule Ket.Ops.RequestTraces.List do
  @moduledoc "Op `request_traces.list` (13 §18)."
  alias Ket.Ops.Page
  alias Ket.Ops.RequestTraces.{Schemas, Shared, Trace}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesListInput",
      type: :object,
      properties:
        Map.put(Schemas.list_props(), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesListOutput",
      type: :object,
      properties: %{requests: Schemas.list_output(), next: Page.next()}
    })
  end

  use Ket.Op,
    name: "request_traces.list",
    summary: "List kept request traces",
    description: """
    Lists the environment's kept request traces, newest first (the requests request_trace_settings kept: errors,
    slow, forced and sampled ones): type, route, status, duration_us / ttfb_us / post_us, model, user, key, span and
    error counts, keep_reason and the kinds of linked records you may open. Default range: the last 24 hours
    (from/to). Filters: type, route, method, op, status, status_class (5 = 5xx), min_duration_ms, error_code,
    has_error, model, provider, keep_reason, user_id, key_id, script_id, link_kind, source (dashboard, scripts,
    custom_route, ai_proxy, other), behind an edge edge_kind (railway, cloudflare), edge_region, edge_request_id (a
    ray id), min_edge_queue_ms, and on Railway replica_id, replica_region, deployment_id. ip and distinct_id are null without pii:read. Open one with request_traces.get. Paged with limit (default 50) and after.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/request-traces"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          type: "ai",
          min_duration_ms: 3000,
          limit: 1
        },
        output: %{requests: [Trace.example()], next: "MTc2NDQ5NzEyMzUxMjowMTkz"},
        note: "the newest slow AI request"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Shared.list(actor, opts[:target].env_id, input, opts)
end

defmodule Ket.Ops.RequestTraces.Get do
  @moduledoc "Op `request_traces.get` (13 §18)."
  alias Ket.Ops.RequestTraces.{Schemas, Shared}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesGetInput",
      type: :object,
      properties:
        Map.put(Schemas.get_props(), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesGetOutput",
      type: :object,
      properties: Schemas.get_output()
    })
  end

  use Ket.Op,
    name: "request_traces.get",
    summary: "Get a request trace",
    description: """
    Opens one kept request by id: a req_ or air_ id (from the ket-request-id header), a 32-hex trace id, the
    client's x-request-id or the edge's request id (X-Railway-Request-Id, a Cloudflare ray id) (those in from/to,
    default the last 24 hours). Returns the summary, the span tree
    (name, kind, start_us offset, duration_us, status, cached, phase: work after the response, aggregate for hot
    loops, attributes, events), the linked records you may open (AI request, script invocations, crash, agent run,
    webhook delivery, ...) with their dashboard path, and the script invocations that name the request (follow_up:
    ran after it), and edge: the HTTP log of Railway's or Cloudflare's edge (edge status, region, time at the edge vs
    upstream; Cloudflare: cache, firewall events, Worker outcome). Cloudflare Worker spans of the trace or ray id are
    among the spans (ket.source cloudflare). format "tree" returns a compact indented tree in
    tree instead of spans, to explain where the time went. not_found when the request was not kept or expired.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/request-traces/:id"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz"},
        output: Schemas.get_example(),
        note: "a kept AI request"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "air_01jf8x2m4kq7w3v9b5n6t0r1yz",
          format: "tree"
        },
        output:
          Schemas.get_example(%{
            spans: [],
            tree:
              "edge us-west2 200 4221.00ms (upstream 4214.00ms)\nPOST /ai/v1/chat/completions 4215.10ms @0.00ms\n  ai.route 1.20ms @0.40ms [cached]\n  ai.upstream 4190.00ms @2.10ms [-> ai_request air_01jf8x2m4kq7w3v9b5n6t0r1yz]"
          }),
        note: "the same request as a tree"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Shared.get(actor, opts[:target].env_id, input, opts)
end

defmodule Ket.Ops.RequestTraces.ListInstance do
  @moduledoc "Op `request_traces.list_instance` (13 §19 `/admin/requests`): kept requests without an environment."
  alias Ket.Ops.Page
  alias Ket.Ops.RequestTraces.{Schemas, Shared, Trace}
  alias Ket.Traces.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesListInstanceInput",
      type: :object,
      properties:
        Map.put(Schemas.list_props(), :org_id, %Schema{
          type: :string,
          description: "Organization id (`org_...`)"
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesListInstanceOutput",
      type: :object,
      properties: %{requests: Schemas.list_output(), next: Page.next()}
    })
  end

  use Ket.Op,
    name: "request_traces.list_instance",
    summary: "List kept env-less request traces",
    description: """
    Lists kept traces of requests that named no environment (sign-in, OAuth, the OpenAPI document,
    unauthenticated calls), newest first, with the filters and fields of request_traces.list (default range the
    last 24 hours). Kept per request_trace_settings.get_instance. Needs instance admin. Paged with limit and after.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/request-traces"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    pii_output: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", status_class: 5, limit: 1},
        output: %{
          requests: [
            Trace.example(%{
              env_id: nil,
              type: "oauth",
              route: "/oauth/token",
              status: 502,
              error_code: "unavailable",
              keep_reason: "error",
              model: nil,
              alias: nil,
              provider: nil,
              ai_cache: nil,
              ai_request_id: nil,
              script_ids: [],
              invocation_ids: [],
              link_kinds: []
            })
          ],
          next: nil
        },
        note: "the newest failed env-less request"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Shared.list(actor, Store.instance_env(), input, opts)
end

defmodule Ket.Ops.RequestTraces.GetInstance do
  @moduledoc "Op `request_traces.get_instance` (13 §19 `/admin/requests`): one kept env-less request."
  alias Ket.Ops.RequestTraces.{Schemas, Shared}
  alias Ket.Traces.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesGetInstanceInput",
      type: :object,
      properties:
        Map.put(Schemas.get_props(), :org_id, %Schema{
          type: :string,
          description: "Organization id (`org_...`)"
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesGetInstanceOutput",
      type: :object,
      properties: Schemas.get_output()
    })
  end

  use Ket.Op,
    name: "request_traces.get_instance",
    summary: "Get an env-less request trace",
    description: """
    Opens one kept request that named no environment, by req_ id, 32-hex trace id, the client's x-request-id or
    the edge's request id,
    with the output of request_traces.get (summary, span tree, links, edge, format "tree"). Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/request-traces/:id"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    pii_output: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz"},
        output: Schemas.get_example(),
        note: "one env-less request"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Shared.get(actor, Store.instance_env(), input, opts)
end
