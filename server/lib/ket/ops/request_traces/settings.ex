defmodule Ket.Ops.RequestTraces.Fields do
  # the `request_trace_settings.*` schema parts; their own module so the schemas can call them at compile time
  @moduledoc false
  alias Ket.Traces.Settings
  alias OpenApiSpex.Schema

  @doc false
  # the 13 §16.1 settings; `nullable?` for update inputs (null clears a key back to its default)
  def fields(nullable?) do
    %{
      enabled: %Schema{
        type: :boolean,
        nullable: nullable?,
        description: "store traces at all (default true)"
      },
      percent: %Schema{
        type: :number,
        minimum: 0,
        maximum: 100,
        nullable: nullable?,
        description:
          "share of matching requests kept, 2 decimals (default 5 on production, 100 elsewhere, 0 instance)"
      },
      expression: %Schema{
        type: :string,
        maxLength: 4096,
        nullable: nullable?,
        description:
          "KEX boolean over the request variables a request must match; \"\" keeps every request"
      },
      ttl_days: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 90,
        nullable: nullable?,
        description: "days a kept trace is stored (default 7)"
      },
      always_keep_errors: %Schema{
        type: :boolean,
        nullable: nullable?,
        description:
          "keep 5xx, failed spans and script errors whatever percent and expression say (default true)"
      },
      slow_ms: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "keep requests slower than this like errors (default none)"
      },
      record_ratio: %Schema{
        type: :number,
        minimum: 0,
        maximum: 1,
        nullable: nullable?,
        description: "share of requests recorded at all, decided at the start (default 1)"
      },
      max_per_s: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 10_000,
        nullable: nullable?,
        description: "kept traces per second per node, burst 5x (default 20)"
      },
      max_spans: %Schema{
        type: :integer,
        minimum: 64,
        maximum: 2048,
        nullable: nullable?,
        description: "spans per trace before they merge into aggregates (default 512)"
      },
      capture: %Schema{
        type: :object,
        nullable: nullable?,
        properties: %{
          db_statements: %Schema{
            type: :boolean,
            description: "statement templates on query spans"
          },
          script_logs: %Schema{type: :boolean, description: "script log lines as span events"}
        },
        additionalProperties: false,
        description: "span detail switches (default both true)"
      }
    }
  end

  @position %Schema{
    type: :object,
    nullable: true,
    description: "a compile error: 1-based line and column, message, hint",
    properties: %{
      line: %Schema{type: :integer},
      col: %Schema{type: :integer},
      message: %Schema{type: :string},
      hint: %Schema{type: :string, nullable: true}
    }
  }

  @doc false
  def position, do: @position

  @doc false
  def updatable, do: Enum.map(Settings.fields(), &String.to_existing_atom/1)
end

defmodule Ket.Ops.RequestTraces.Settings do
  @moduledoc "Output of the `request_trace_settings.*` get/update Ops (13 §16.1): one scope's settings."
  require OpenApiSpex
  alias Ket.Ops.RequestTraces.Fields
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RequestTraceSettings",
    type: :object,
    properties: %{
      scope: %Schema{type: :string, enum: ["env", "instance"]},
      env_id: %Schema{type: :string, nullable: true},
      settings: %Schema{
        type: :object,
        properties: Fields.fields(false),
        description: "the effective values"
      },
      overrides: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "settings stored at this scope; the others are defaults"
      },
      expression_error: %Schema{
        Fields.position()
        | description: "the stored expression no longer compiles: nothing matches it until fixed"
      },
      expression_disabled_until: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "over 100 expression errors in a minute switch it off for 10 minutes on a node (only errors and forced requests are kept)"
      },
      node: %Schema{
        type: :object,
        description: "this node's switches",
        properties: %{
          traces: %Schema{type: :boolean, description: "KET_TRACES"},
          max_per_s: %Schema{type: :integer, description: "KET_TRACES_MAX_PER_S"}
        }
      }
    }
  })

  @doc false
  def view(v) do
    Map.update!(v, :settings, fn s ->
      Map.new(s, fn {k, x} -> {String.to_existing_atom(k), x} end)
    end)
  end

  @doc false
  def example(extra \\ %{}) do
    Map.merge(
      %{
        scope: "env",
        env_id: "env_01h455vb4pex5vsknk084sn02q",
        settings: %{
          enabled: true,
          percent: 5.0,
          expression: "request.type == \"ai\" && response.duration_ms > 3000",
          ttl_days: 7,
          always_keep_errors: true,
          slow_ms: nil,
          record_ratio: 1.0,
          max_per_s: 20,
          max_spans: 512,
          capture: %{db_statements: true, script_logs: true}
        },
        overrides: ["expression"],
        expression_error: nil,
        expression_disabled_until: nil,
        node: %{traces: true, max_per_s: 200}
      },
      extra
    )
  end
end

defmodule Ket.Ops.RequestTraces.SettingsGet do
  @moduledoc "Op `request_trace_settings.get` (13 §16.1, §18)."
  alias Ket.Ops.RequestTraces.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "request_trace_settings.get",
    summary: "Get request trace settings",
    description: """
    Request analysis settings of the environment: every public request is recorded as a span tree and decided at
    its end. Kept: errors (5xx, failed spans, script errors) when always_keep_errors, requests slower than slow_ms,
    `ket-trace: force` from an sk/pat/sat key or a member session; then requests that match expression (KEX over
    the request_trace_settings.variables) and fall in percent (by trace id, the same on every node), within
    max_per_s. Returns the effective values, which are stored here (overrides), a stored expression that no longer
    compiles, the error breaker and this node's KET_TRACES switches.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/request-traces/settings"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(),
        note: "a production env that keeps slow AI requests"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    env = Ket.Tenancy.get_environment(opts[:target].env_id)
    {:ok, Settings.view(Ket.Traces.Settings.view(env))}
  end
end

defmodule Ket.Ops.RequestTraces.SettingsUpdate do
  @moduledoc "Op `request_trace_settings.update` (13 §16.1, §18): compiles the expression, refuses errors with positions."
  alias Ket.Ops.RequestTraces.{Fields, Settings}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsUpdateInput",
      type: :object,
      properties:
        Map.put(Fields.fields(true), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "request_trace_settings.update",
    summary: "Change request trace settings",
    description: """
    Changes the environment's request analysis settings: enabled, percent (0-100), expression (KEX boolean over
    request_trace_settings.variables, e.g. request.type == "ai" && response.duration_ms > 3000; "" keeps every
    request), ttl_days (1-90), always_keep_errors, slow_ms, record_ratio (0-1, decided at the request's start),
    max_per_s, max_spans (64-2048), capture {db_statements, script_logs}. Omitted keys are kept; null returns one to
    its default. The expression is compiled first: an error is invalid_input with line and col. Every node applies
    the change within seconds. Audited.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/request-traces/settings"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          expression: "request.type == \"ai\" && response.duration_ms > 3000"
        },
        output: Settings.example(),
        note: "keep slow AI requests (and every error)"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patch = input |> Ket.Op.params() |> Map.merge(Ket.Op.nulls(opts, Fields.updatable()))
    env = Ket.Tenancy.get_environment(opts[:target].env_id)

    with {:ok, view, diff} <- Ket.Traces.Settings.update(env, Map.delete(patch, :env_id)),
         do: {:ok, Settings.view(view), %{request_traces: diff}}
  end
end

defmodule Ket.Ops.RequestTraces.InstanceGet do
  @moduledoc "Op `request_trace_settings.get_instance` (13 §16.1): the set for requests without an environment."
  alias Ket.Ops.RequestTraces.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsGetInstanceInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Organization id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "request_trace_settings.get_instance",
    summary: "Get instance request trace settings",
    description: """
    Request analysis settings for requests that name no environment (sign-in, OAuth, the OpenAPI document,
    unauthenticated calls): the same keys as request_trace_settings.get, defaults percent 0 (only errors, slow and
    forced requests are kept). Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/orgs/:org_id/admin/request-traces/settings"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output:
          Settings.example(%{
            scope: "instance",
            env_id: nil,
            settings: %{
              enabled: true,
              percent: 0.0,
              expression: "",
              ttl_days: 7,
              always_keep_errors: true,
              slow_ms: 2000,
              record_ratio: 1.0,
              max_per_s: 20,
              max_spans: 512,
              capture: %{db_statements: true, script_logs: true}
            },
            overrides: ["slow_ms"]
          }),
        note: "errors and requests over 2 s"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, Settings.view(Ket.Traces.Settings.view(:instance))}
end

defmodule Ket.Ops.RequestTraces.InstanceUpdate do
  @moduledoc "Op `request_trace_settings.update_instance` (13 §16.1)."
  alias Ket.Ops.RequestTraces.{Fields, Settings}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsUpdateInstanceInput",
      type: :object,
      properties:
        Map.put(Fields.fields(true), :org_id, %Schema{
          type: :string,
          description: "Organization id (`org_...`)"
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "request_trace_settings.update_instance",
    summary: "Change instance request trace settings",
    description: """
    Changes the request analysis settings for requests that name no environment, with the keys of
    request_trace_settings.update (null returns one to its default; the expression is compiled first, an error is
    invalid_input with line and col). Every node applies the change within seconds. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/orgs/:org_id/admin/request-traces/settings"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", percent: 1},
        output:
          Settings.example(%{
            scope: "instance",
            env_id: nil,
            settings: %{
              enabled: true,
              percent: 1.0,
              expression: "",
              ttl_days: 7,
              always_keep_errors: true,
              slow_ms: nil,
              record_ratio: 1.0,
              max_per_s: 20,
              max_spans: 512,
              capture: %{db_statements: true, script_logs: true}
            },
            overrides: ["percent"]
          }),
        note: "sample 1 % of env-less requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patch = input |> Ket.Op.params() |> Map.merge(Ket.Op.nulls(opts, Fields.updatable()))

    with {:ok, view, diff} <- Ket.Traces.Settings.update(:instance, Map.delete(patch, :org_id)),
         do: {:ok, Settings.view(view), %{request_traces: diff}}
  end
end

defmodule Ket.Ops.RequestTraces.Variables do
  @moduledoc "Op `request_trace_settings.variables` (13 §16.2, §18): the variables a trace expression reads."
  alias Ket.Traces.Vars
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsVariablesInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceVariables",
      type: :object,
      properties: %{
        variables: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              type: %Schema{type: :string, enum: ["string", "number", "bool", "list"]},
              description: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "request_trace_settings.variables",
    summary: "List request trace expression variables",
    description: """
    The variables a request trace expression (request_trace_settings.update) reads, with their KEX types: request.*
    (id, type, route, method, op, time, hour, weekday, ip, user_agent, bytes_in, sdk), response.* (status,
    error_code, duration_ms, ttfb_ms, post_ms, bytes_out, streamed, client_aborted), geo.*, auth.*, user.*, env.*,
    project.id, ai.*, scripts.*, cache.hits, trace.*. Absent values are null and a comparison with null is false.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/request-traces/variables"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          variables: [
            %{
              name: "request.type",
              type: "string",
              description: "ingest, flags, ofrep, computed, ai, api, ..."
            },
            %{
              name: "response.duration_ms",
              type: "number",
              description: "root start to the last byte"
            }
          ]
        },
        note: "two of the variables"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{variables: Vars.list()}}
end

defmodule Ket.Ops.RequestTraces.Test do
  @moduledoc "Op `request_trace_settings.test` (13 §16.3, §18): an expression against sample variables."
  alias Ket.Ops.RequestTraces.{Fields, Shared, Trace}
  alias Ket.Tenancy
  alias Ket.Traces.{Read, Settings}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        expression: %Schema{
          type: :string,
          maxLength: 4096,
          description: "the KEX expression (default: the env's stored one)"
        },
        samples: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "variable maps, e.g. {\"request.type\": \"ai\", \"response.duration_ms\": 4100}; without samples the stored kept requests in from/to are used"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "stored requests from (default 24 hours ago)"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "stored requests to (default now)"
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 200,
          description: "stored requests to test, newest first (default 50)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTraceSettingsTestOutput",
      type: :object,
      properties: %{
        expression: %Schema{type: :string},
        error: Fields.position(),
        matches: %Schema{type: :integer, description: "samples the expression keeps"},
        results: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              index: %Schema{type: :integer},
              request_id: %Schema{
                type: :string,
                nullable: true,
                description: "the stored request tested (null for a given sample)"
              },
              match: %Schema{type: :boolean},
              values: %Schema{
                type: :object,
                additionalProperties: true,
                nullable: true,
                description: "a stored request's values of the variables the expression reads"
              },
              error: %Schema{
                type: :string,
                nullable: true,
                description: "a runtime error (the request would not match)"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "request_trace_settings.test",
    summary: "Test a request trace expression",
    description: """
    Evaluates a request trace expression (default: the environment's stored one) against up to 100 sample variable
    maps (names as in request_trace_settings.variables, e.g. {"request.type": "ai", "response.duration_ms": 4100};
    missing ones are null) and returns which match. Without samples it tests the kept requests stored in from/to
    (default the last 24 hours, newest first, limit default 50): each result names the request_id and the values
    of the variables the expression reads. A compile error comes back in error with line and col (nothing is
    evaluated); a runtime error is reported per sample and counts as no match, as on live requests. Stores nothing.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/request-traces/test"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          expression: "request.type == \"ai\" && response.duration_ms > 3000",
          samples: [
            %{"request.type" => "ai", "response.duration_ms" => 4100},
            %{"request.type" => "flags", "response.duration_ms" => 4100}
          ]
        },
        output: %{
          expression: "request.type == \"ai\" && response.duration_ms > 3000",
          error: nil,
          matches: 1,
          results: [
            %{index: 0, request_id: nil, match: true, values: nil, error: nil},
            %{index: 1, request_id: nil, match: false, values: nil, error: nil}
          ]
        },
        note: "only the AI request is kept"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          expression: "response.duration_ms > 3000",
          limit: 1
        },
        output: %{
          expression: "response.duration_ms > 3000",
          error: nil,
          matches: 1,
          results: [
            %{
              index: 0,
              request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
              match: true,
              values: %{"response.duration_ms" => 4212},
              error: nil
            }
          ]
        },
        note: "against the newest stored request"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    src =
      input.expression || Settings.view(Tenancy.get_environment(env_id)).settings["expression"]

    if input.samples do
      {:ok,
       Settings.test(src, input.samples)
       |> Map.update!(
         :results,
         &Enum.map(&1, fn r -> Map.merge(r, %{request_id: nil, values: nil}) end)
       )}
    else
      stored(actor, env_id, src, input, opts)
    end
  end

  # 13 §18: the expression against the env's stored kept requests (their §16.2 variables rebuilt from the summary)
  defp stored(actor, env_id, src, input, opts) do
    filters = %{from: Shared.dt(input.from), to: Shared.dt(input.to), limit: input.limit || 50}
    o = Keyword.take(opts, [:conn]) ++ [mask_pii: Trace.mask?(actor, opts[:target])]

    with {:ok, %{requests: rows}} <- Read.list(env_id, filters, o) do
      vars = Enum.map(rows, &Read.vars/1)
      refs = Settings.refs(src)
      out = Settings.test(src, vars)

      results =
        Enum.map(out.results, fn r ->
          v = Enum.at(vars, r.index)
          Map.merge(r, %{request_id: v["request.id"], values: Map.take(v, refs)})
        end)

      {:ok, %{out | results: results}}
    end
  end
end
