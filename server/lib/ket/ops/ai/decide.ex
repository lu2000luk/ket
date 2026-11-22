defmodule Ket.Ops.AI.Decide.Run do
  @moduledoc "Op `ai_decide.run` (04 §7.5, §18.1): smartDecide from the app API, the same `Ket.AI.Decide.run/3`."
  alias Ket.AI.Decide
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDecideRunInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        mode: %Schema{type: :string, enum: ["pickModel", "classify", "boolean"]},
        candidates: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 100,
          description:
            "pickModel: alias slugs (default every chat alias with a usage description)"
        },
        labels: %Schema{
          type: :array,
          items: %Schema{type: :string, maxLength: 200},
          maxItems: 50,
          description: "classify: the labels"
        },
        question: %Schema{type: :string, maxLength: 4096, description: "boolean: the question"},
        input: %Schema{type: :string, maxLength: 16_384, description: "the text to decide on"},
        instructions: %Schema{type: :string, maxLength: 16_384},
        timeout_ms: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 10_000,
          description: "default 300"
        },
        cache_ttl_ms: %Schema{type: :integer, minimum: 1, description: "default 600000"},
        min_confidence: %Schema{type: :number, minimum: 0, maximum: 1}
      },
      required: [:env_id, :mode],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDecideRunOutput",
      type: :object,
      properties: %{
        choice: %Schema{
          nullable: true,
          description: "the alias, label or boolean; null when there is no decision"
        },
        confidence: %Schema{type: :number, nullable: true},
        status: %Schema{
          type: :string,
          enum: ["ok", "cached", "timeout", "error", "low_confidence", "no_decider"]
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_decide.run",
    summary: "Run smartDecide",
    description: """
    The script API's utils.smartDecide as an Op (04 §7.5): asks the environment's decision model (alias ket.decider,
    by default the cheapest catalog model with json_schema) to pick one of `candidates` (pickModel, aliases with a
    usage description), one of `labels` (classify) or true/false for `question` (boolean), about `input`.
    Answers are cached 10 minutes per input. `choice` is null with status timeout, error, low_confidence or
    no_decider when there is no decision. The decision call is logged with purpose decision.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/decide"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          mode: "classify",
          labels: ["billing", "bug", "other"],
          input: "I was charged twice"
        },
        output: %{choice: "billing", confidence: 0.92, status: "ok"},
        note: "classify a support message"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    args = input |> Ket.Op.params() |> Map.drop([:env_id])

    with {:ok, out} <-
           Decide.run(opts[:target].env_id, args, parent_request_id: actor.request_id),
         do: {:ok, Map.take(out, [:choice, :confidence, :status])}
  end
end
