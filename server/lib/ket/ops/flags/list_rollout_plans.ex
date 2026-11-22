defmodule Ket.Ops.Flags.ListRolloutPlans do
  @moduledoc "Op `flags.list_rollout_plans` (05 §5.1): an environment's rollout plans."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.{Flags.RolloutPlan, Page}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListRolloutPlansInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, description: "only this flag's plans"},
          status: %Schema{
            type: :string,
            enum: ["active", "paused", "halted", "completed", "cancelled"]
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListRolloutPlansOutput",
      type: :object,
      properties: %{plans: %Schema{type: :array, items: RolloutPlan}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "flags.list_rollout_plans",
    summary: "List rollout plans",
    description: """
    Lists the environment's incremental rollout plans, oldest first, `limit` per page (default 50); pass `next` as
    `after` for the following page. Filter by flag `key` and by `status` (e.g. active to see what is still moving,
    paused to see what needs a human).
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/rollout-plans"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "active"},
        output: %{plans: [RolloutPlan.example()], next: nil},
        note: "plans still advancing"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o = [key: input.key, status: input.status] ++ Page.opts(input)

    with {:ok, {plans, next}} <- Rollouts.page(opts[:target].env_id, o),
         do: {:ok, %{plans: Enum.map(plans, &RolloutPlan.render/1), next: next}}
  end
end
