defmodule Ket.Ops.AI.Status.Get do
  @moduledoc "Op `ai_status.get` (04 §25.4): provider and target health, uptime and incidents."
  alias Ket.AI.Endpoints
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiStatusGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @status %Schema{type: :string, enum: ["operational", "degraded", "down"]}
    @incident %Schema{
      type: :object,
      properties: %{
        kind: %Schema{type: :string, enum: ["open", "auth", "degraded"]},
        started_at: %Schema{type: :string, format: :"date-time"},
        duration_ms: %Schema{type: :integer}
      }
    }

    OpenApiSpex.schema(%{
      title: "AiStatusGetOutput",
      type: :object,
      properties: %{
        status: @status,
        providers: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              provider_id: %Schema{type: :string},
              slug: %Schema{type: :string},
              api_type: %Schema{type: :string},
              usable: %Schema{type: :boolean},
              unusable_reason: %Schema{type: :string, nullable: true},
              status: @status,
              targets: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    upstream_model: %Schema{type: :string},
                    state: %Schema{type: :string, enum: ["closed", "open", "half_open"]},
                    status: %Schema{
                      type: :integer,
                      description: "0 healthy, -1 degraded/throttled, -2 half-open, -3 open"
                    },
                    factor: %Schema{type: :number},
                    uptime_last_30m: %Schema{type: :number, nullable: true},
                    uptime_last_30d: %Schema{type: :number, nullable: true},
                    requests_last_30d: %Schema{type: :integer},
                    incidents: %Schema{type: :array, items: @incident}
                  }
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_status.get",
    summary: "Read AI provider status",
    description: """
    Health of the environment's AI providers and their targets (alias targets, direct models and any target with
    recent traffic): circuit breaker state (closed, open, half_open), the selection factor, uptime in percent over
    the last 30 minutes and 30 days (from logged requests: provider errors count against it, client aborts do
    not), and recent incidents (breaker-open periods, rejected keys, degraded periods announced by other nodes).
    status is operational, degraded or down per provider and overall. Breaker state and incidents are this node's.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/status"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          status: "degraded",
          providers: [
            %{
              provider_id: "prv_01h455vb4pex5vsknk084sn02q",
              slug: "ant",
              api_type: "anthropic",
              usable: true,
              unusable_reason: nil,
              status: "degraded",
              targets: [
                %{
                  upstream_model: "claude-sonnet-5-5",
                  state: "half_open",
                  status: -2,
                  factor: 0.1,
                  uptime_last_30m: 81.5,
                  uptime_last_30d: 99.93,
                  requests_last_30d: 18_400,
                  incidents: [
                    %{kind: "open", started_at: "2026-03-01T10:02:00Z", duration_ms: 30_000}
                  ]
                }
              ]
            }
          ]
        },
        note: "one provider probing after an outage"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, Endpoints.status(opts[:target].env_id, Keyword.take(opts, [:conn]))}
end

defmodule Ket.Ops.AI.Endpoints.List do
  @moduledoc "Op `ai_endpoints.list` (04 §25.4): the endpoints of a model with their stats."
  alias Ket.AI.Endpoints
  alias Ket.AI.Observe.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEndpointsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        model: %Schema{
          type: :string,
          maxLength: 300,
          description: "an alias slug or a `<provider_slug>/<upstream_model>` direct name"
        },
        buckets: %Schema{
          type: :boolean,
          description: "also return each endpoint's 5-minute uptime buckets of the last 30 days"
        }
      },
      required: [:env_id, :model],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEndpointsListOutput",
      type: :object,
      properties: %{
        data: %Schema{
          type: :object,
          description:
            "OpenRouter's /models/{id}/endpoints `data`, Ket's figures under each endpoint's `ket`",
          properties: %{
            id: %Schema{type: :string},
            name: %Schema{type: :string},
            created: %Schema{type: :integer},
            description: %Schema{type: :string},
            architecture: %Schema{type: :object, additionalProperties: true},
            endpoints: %Schema{
              type: :array,
              items: %Schema{type: :object, additionalProperties: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_endpoints.list",
    summary: "List a model's endpoints with stats",
    description: """
    The endpoints (targets) of an alias or a direct model name in the environment, in OpenRouter's
    /models/{id}/endpoints shape (the same as GET /ai/v1/models/{model}/endpoints): per endpoint the provider,
    context length, max completion tokens, pricing (USD per token as strings), supported parameters, health
    status (0 healthy, -1 degraded, -2 half-open, -3 open), uptime_last_30m, latency_last_30m (TTFT ms) and
    throughput_last_30m (tokens per second) percentiles. Each endpoint's `ket` object adds the provider id,
    weight, priority, breaker state, incidents and the same figures over 30 days; buckets: true adds the
    5-minute uptime buckets of the last 30 days. Stats come from logged requests (not log level none).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/endpoints"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", model: "chat-fast"},
        output: %{
          data: %{
            id: "chat-fast",
            name: "chat-fast",
            created: 0,
            description: "fast general chat",
            architecture: %{
              "modality" => "text+image->text",
              "input_modalities" => ["text", "image"],
              "output_modalities" => ["text"],
              "tokenizer" => nil,
              "instruct_type" => nil
            },
            endpoints: [
              %{
                "name" => "Anthropic | claude-haiku-5",
                "tag" => "ant",
                "context_length" => 200_000,
                "pricing" => %{"prompt" => "0.000001", "completion" => "0.000005"},
                "status" => 0,
                "uptime_last_30m" => 100.0
              }
            ]
          }
        },
        note: "an alias with one target (endpoint fields shortened)"
      }
    ]

  @impl true
  # members and agents see what an sk key sees (direct names included)
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    ch = Keyword.take(opts, [:conn])
    now = System.os_time(:millisecond)

    with {:ok, out} <- Endpoints.endpoints(env_id, input.model, :sk, ch ++ [now_ms: now]) do
      if Map.get(input, :buckets) == true,
        do:
          {:ok,
           update_in(
             out,
             ["data", "endpoints"],
             &Enum.map(&1, fn e -> buckets(e, env_id, now, ch) end)
           )},
        else: {:ok, out}
    end
  end

  defp buckets(e, env_id, now, ch) do
    k = e["ket"]

    b =
      case Read.uptime_buckets(env_id, k["provider_id"], k["upstream_model"], now, ch) do
        {:ok, rows} ->
          for r <- rows,
              do: %{
                "start" => DateTime.to_iso8601(r.start),
                "requests" => r.requests,
                "errors" => r.errors
              }

        {:error, _} ->
          nil
      end

    put_in(e, ["ket", "uptime_buckets"], b)
  end
end
