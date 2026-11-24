defmodule Ket.Ops.Feedback.Update do
  @moduledoc "Op `feedback.update` (06 §3.3, §7): triage one piece of feedback."

  alias Ket.Feedback.Inbox
  alias Ket.Ops.Feedback.{Item, Patch}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackUpdateInput",
      type: :object,
      properties:
        Map.merge(Patch.properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`fbk_` id"},
          sentiment: %Schema{
            type: :string,
            maxLength: 32,
            description: "re-classify: a configured option value, snapshotted now"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback.update",
    summary: "Triage one piece of feedback",
    description: """
    Changes the inbox fields of one feedback row: status (new, triaged, in_progress, closed, spam),
    assignee_member_id, priority 1..5, category, tags (replaced); null clears assignee, priority or category.
    Omitted fields are kept. The stored sentiment never changes with the configuration; pass sentiment (a configured
    option value) to re-classify the row, which snapshots that option's label and score as of now.
    """,
    permission: "feedback:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/environments/:env_id/feedback/:id"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "fbk_01h455vb4pex5vsknk084sn02q",
          status: "triaged",
          priority: 2,
          tags: ["checkout"]
        },
        output: Item.example(%{status: "triaged", priority: 2, tags: ["checkout"]}),
        note: "triage a bug report"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    patch =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, Patch.nullable()))

    with {:ok, {old, new}} <- Inbox.update(target.env_id, input.id, patch) do
      mask? = not Ket.Authz.can?(actor, "pii:read", target)

      changes =
        Map.new(patch, fn {k, _} -> {k, [Map.get(old, field(k)), Map.get(new, field(k))]} end)

      {:ok, Inbox.render(new, mask_pii: mask?), changes}
    end
  end

  defp field(:sentiment), do: :sentiment_value
  defp field(k), do: k
end
