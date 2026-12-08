defmodule Ket.Ops.AI.Request do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiRequest",
    type: :object,
    description: "one logged AI proxy request (04 §12, §17.2)",
    properties: %{
      id: %Schema{type: :string, description: "air_ id"},
      ts: %Schema{type: :string, format: :"date-time"},
      status: %Schema{type: :string, description: "ok | error | upstream_error | client_aborted"},
      http_status: %Schema{type: :integer},
      error_code: %Schema{type: :string, nullable: true},
      error_message: %Schema{
        type: :string,
        nullable: true,
        description: "the provider's own error message (secrets scrubbed)"
      },
      requested_model: %Schema{type: :string},
      upstream_model: %Schema{type: :string},
      provider_id: %Schema{type: :string, nullable: true},
      provider_slug: %Schema{type: :string},
      api_type: %Schema{type: :string},
      key_id: %Schema{type: :string, nullable: true},
      key_kind: %Schema{type: :string},
      user_id: %Schema{type: :string, nullable: true},
      app_user_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
      conversation_id: %Schema{type: :string, nullable: true},
      message_id: %Schema{type: :string, nullable: true},
      stream: %Schema{type: :boolean},
      usage: %Schema{
        type: :object,
        properties: %{
          input: %Schema{type: :integer},
          output: %Schema{type: :integer},
          cache_read: %Schema{type: :integer},
          cache_write_5m: %Schema{type: :integer},
          cache_write_1h: %Schema{type: :integer},
          reasoning: %Schema{type: :integer},
          audio_seconds_in: %Schema{
            type: :number,
            description: "audio sent to the model (realtime)"
          },
          audio_seconds_out: %Schema{
            type: :number,
            description: "audio the model sent back (realtime)"
          }
        }
      },
      model_kind: %Schema{type: :string, description: "chat | realtime | … (04 §24.1, §25.7)"},
      usage_estimated: %Schema{type: :boolean},
      cost_micros: %Schema{type: :integer},
      upstream_cost_micros: %Schema{type: :integer, nullable: true},
      latency_ms: %Schema{type: :integer},
      ttft_ms: %Schema{type: :integer},
      ket_overhead_us: %Schema{type: :integer},
      attempts: %Schema{type: :integer},
      finish_reason: %Schema{type: :string, nullable: true},
      abort_action: %Schema{type: :string, nullable: true},
      ingress_format: %Schema{type: :string},
      egress_format: %Schema{type: :string},
      route_reason: %Schema{type: :string},
      client: %Schema{type: :string, nullable: true},
      trace_id: %Schema{type: :string, nullable: true},
      log_level: %Schema{type: :string, enum: ["metadata", "full"]},
      log_level_source: %Schema{type: :string, enum: ["env", "header", "script", "opt_out"]},
      has_body: %Schema{type: :boolean},
      properties: %Schema{type: :object, additionalProperties: true},
      app: %Schema{
        type: :string,
        nullable: true,
        description: "app attribution: ket-app, X-Title or the HTTP-Referer host (04 §25.4)"
      },
      insured: %Schema{
        type: :boolean,
        description:
          "zero-completion insurance: no output and a provider error or empty response, cost 0"
      },
      provider_cost_micros: %Schema{
        type: :integer,
        description: "what the provider charges (equals cost_micros unless insured)"
      },
      alias_id: %Schema{type: :string, nullable: true, description: "`mdl_...` the serving alias"},
      alias: %Schema{type: :string, nullable: true},
      origin: %Schema{
        type: :string,
        enum: ["app", "ket_agent", "ket_feature", "script"],
        description:
          "app traffic, the dashboard agent (ket_agent), a Ket feature or a script's own inference (04 §17.2)"
      },
      purpose: %Schema{
        type: :string,
        nullable: true,
        description:
          "ket_agent: smart | fast | small; ket_feature: decision, judge, playground, ...; script: the hook id"
      },
      script_version: %Schema{
        type: :string,
        nullable: true,
        description: "script: the calling script version (`scv_...`)"
      },
      invocation_id: %Schema{
        type: :string,
        nullable: true,
        description: "script: the calling invocation (`inv_...`)"
      }
    }
  })

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "air_01h455vb4pex5vsknk084sn02q",
          ts: "2026-03-01T10:00:00.123Z",
          status: "ok",
          http_status: 200,
          error_code: nil,
          error_message: nil,
          requested_model: "ant/claude-sonnet-5-5",
          upstream_model: "claude-sonnet-5-5",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          provider_slug: "ant",
          api_type: "anthropic",
          key_id: "key_01h455vb4pex5vsknk084sn02q",
          key_kind: "sk",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          app_user_id: nil,
          conversation_id: nil,
          message_id: "msg_01h455vb4pex5vsknk084sn02q",
          stream: true,
          usage: %{
            input: 120,
            output: 340,
            cache_read: 0,
            cache_write_5m: 0,
            cache_write_1h: 0,
            reasoning: 0,
            audio_seconds_in: 0.0,
            audio_seconds_out: 0.0
          },
          model_kind: "chat",
          usage_estimated: false,
          cost_micros: 5_460,
          upstream_cost_micros: nil,
          latency_ms: 2_140,
          ttft_ms: 410,
          ket_overhead_us: 380,
          attempts: 1,
          finish_reason: "end_turn",
          abort_action: nil,
          ingress_format: "an_msg",
          egress_format: "an_msg",
          route_reason: "direct",
          client: nil,
          trace_id: nil,
          log_level: "metadata",
          log_level_source: "env",
          has_body: false,
          properties: %{},
          app: "acme-web",
          insured: false,
          provider_cost_micros: 5_460,
          alias_id: nil,
          alias: nil,
          origin: "app",
          purpose: nil,
          script_version: nil,
          invocation_id: nil
        },
        extra
      )
end

defmodule Ket.Ops.AI.Requests.List do
  @moduledoc "Op `ai_requests.list` (04 §12, §18.1)."
  alias Ket.AI.Observe.Read
  alias Ket.Ops.AI.Request
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRequestsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            from: %Schema{type: :string, format: :"date-time"},
            to: %Schema{type: :string, format: :"date-time", description: "exclusive"},
            status: %Schema{type: :string},
            provider_id: %Schema{type: :string, description: "`prv_...`"},
            upstream_model: %Schema{type: :string},
            requested_model: %Schema{type: :string},
            key_id: %Schema{type: :string, description: "`key_...`"},
            user_id: %Schema{type: :string, description: "`usr_...`"},
            conversation_id: %Schema{type: :string},
            log_level: %Schema{type: :string, enum: ["metadata", "full"]},
            app: %Schema{type: :string, maxLength: 128, description: "the app attribution"},
            origin: %Schema{
              type: :string,
              enum: ["app", "ket_agent", "ket_feature", "script"],
              description: "app traffic only, Ket's own (agent, features) or scripts' inference"
            },
            invocation_id: %Schema{
              type: :string,
              description: "`inv_...`: the model calls of one script invocation"
            }
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRequestsListOutput",
      type: :object,
      properties: %{requests: %Schema{type: :array, items: Request}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_requests.list",
    summary: "List logged AI requests",
    description: """
    Lists the environment's logged AI proxy requests, newest first: model, provider, status, usage, cost_micros,
    latency, log level and whether bodies are stored. Requests at log level none have no row (they still count in
    spend). Filters: from/to, status, provider_id, upstream_model, requested_model, key_id, user_id,
    conversation_id, log_level, app, origin (app, ket_agent for the dashboard agent, ket_feature, script for a
    script's own inference) and invocation_id. app_user_id is null without pii:read. Paged with limit (default 50)
    and after.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/requests"},
    risk: :read,
    toolset: :ai,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{requests: [Request.example()], next: "MTc3MjM1OTIwMDEyMzowMTkz"},
        note: "the newest request"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    filters =
      Ket.Op.params(input)
      |> Map.delete(:env_id)
      |> Map.update(:from, nil, &dt/1)
      |> Map.update(:to, nil, &dt/1)

    Read.list(
      target.env_id,
      filters,
      Keyword.take(opts, [:conn]) ++ [mask_pii: not Ket.Authz.can?(actor, "pii:read", target)]
    )
  end

  defp dt(%DateTime{} = d), do: d

  defp dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end

  defp dt(_), do: nil
end

defmodule Ket.Ops.AI.Requests.Get do
  @moduledoc "Op `ai_requests.get` (04 §12, §18.1)."
  alias Ket.AI.Observe.Read
  alias Ket.Ops.AI.Request
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRequestsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        request_id: %Schema{type: :string, description: "`air_...` (the ket-request-id header)"}
      },
      required: [:env_id, :request_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_requests.get",
    summary: "Read one logged AI request",
    description: """
    Reads one logged AI proxy request by its air_ id (the ket-request-id response header): route, attempts, usage
    and cost breakdown, latency, log level and whether bodies are stored (ai_requests.get_body reads them).
    app_user_id is null without pii:read.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Request,
    http: {:get, "/api/v1/environments/:env_id/ai/requests/:request_id"},
    risk: :read,
    toolset: :ai,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          request_id: "air_01h455vb4pex5vsknk084sn02q"
        },
        output: Request.example(),
        note: "one request"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    Read.get(
      target.env_id,
      input.request_id,
      Keyword.take(opts, [:conn]) ++ [mask_pii: not Ket.Authz.can?(actor, "pii:read", target)]
    )
  end
end

defmodule Ket.Ops.AI.Requests.GetBody do
  @moduledoc "Op `ai_requests.get_body` (04 §12.2, OD-26)."
  alias Ket.AI.Observe.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRequestsGetBodyInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        request_id: %Schema{type: :string, description: "`air_...`"}
      },
      required: [:env_id, :request_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRequestsGetBodyOutput",
      type: :object,
      properties: %{
        request: %Schema{
          description: "the request JSON (redacted, media replaced)",
          nullable: true
        },
        response: %Schema{description: "the response JSON, or the raw SSE text", nullable: true},
        response_kind: %Schema{type: :string, enum: ["json", "sse"]},
        redactions: %Schema{type: :object, additionalProperties: %Schema{type: :integer}},
        masked: %Schema{type: :boolean, description: "every string masked (no pii:read)"}
      }
    })
  end

  use Ket.Op,
    name: "ai_requests.get_body",
    summary: "Read the stored bodies of an AI request",
    description: """
    Reads the stored request and response bodies of a request logged at level full: PII is already redacted
    ([EMAIL_1], [CARD_1], ...) and binary media replaced by {"$media": {mime, bytes, sha256}}. Streamed responses
    come back as the raw SSE text. Without pii:read every string value is masked as [MASKED n chars] while the
    structure, roles, tool names and lengths stay visible. redactions counts the replaced values per kind.
    not_found when the request has no stored bodies or they are past retention.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/requests/:request_id/body"},
    risk: :read,
    toolset: :ai,
    pii_output: true,
    audit_read: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          request_id: "air_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          request: %{
            "model" => "ant/claude-sonnet-5-5",
            "messages" => [%{"role" => "user", "content" => "Mail me at [EMAIL_1]"}]
          },
          response: %{"content" => [%{"type" => "text", "text" => "Sure."}]},
          response_kind: "json",
          redactions: %{"EMAIL" => 1},
          masked: false
        },
        note: "a caller with pii:read"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    Read.body(
      target.env_id,
      input.request_id,
      Keyword.take(opts, [:conn]) ++ [mask_pii: not Ket.Authz.can?(actor, "pii:read", target)]
    )
  end
end
