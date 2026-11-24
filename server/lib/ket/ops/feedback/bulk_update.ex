defmodule Ket.Ops.Feedback.BulkUpdate do
  @moduledoc "Op `feedback.bulk_update` (06 §7): triage many feedback rows at once."

  alias Ket.Feedback.Inbox
  alias Ket.Ops.Feedback.Patch
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackBulkUpdateInput",
      type: :object,
      properties:
        Map.merge(Patch.properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          ids: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 100,
            items: %Schema{type: :string},
            description: "`fbk_` ids"
          }
        }),
      required: [:env_id, :ids],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackBulkUpdateOutput",
      type: :object,
      properties: %{updated: %Schema{type: :integer, description: "rows changed"}}
    })
  end

  use Ket.Op,
    name: "feedback.bulk_update",
    summary: "Triage many feedback rows",
    description: """
    Applies the same change to up to 100 feedback rows of the environment: status, assignee_member_id, priority
    1..5, category, tags (replaced); null clears assignee, priority or category. Unknown ids are skipped; returns
    how many rows changed. Sentiment is not bulk-editable (feedback.update re-classifies one row).
    """,
    permission: "feedback:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/feedback/bulk-update"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ids: ["fbk_01h455vb4pex5vsknk084sn02q"],
          status: "spam"
        },
        output: %{updated: 1},
        note: "mark as spam"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patch =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :ids])
      |> Map.merge(Ket.Op.nulls(opts, Patch.nullable()))

    with {:ok, n} <- Inbox.bulk_update(opts[:target].env_id, input.ids, patch),
         do: {:ok, %{updated: n}, Map.put(patch, :ids, input.ids)}
  end
end
