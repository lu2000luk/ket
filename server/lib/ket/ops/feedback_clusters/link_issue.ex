defmodule Ket.Ops.FeedbackClusters.LinkIssue do
  @moduledoc "Op `feedback_clusters.link_issue` (06 §3.4, §7): link a feedback cluster to an issue."

  alias Ket.Feedback.Clusters
  alias Ket.Ops.FeedbackClusters.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackClustersLinkIssueInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`fcl_` id"},
        issue_id: %Schema{type: :string, nullable: true, description: "`iss_` id; null unlinks"}
      },
      required: [:env_id, :id, :issue_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback_clusters.link_issue",
    summary: "Link a feedback cluster to an issue",
    description: """
    Links a feedback cluster to a crash or bug issue (`iss_` id), or unlinks it with issue_id null. Links are
    always set by a member or script: triage never links on its own.
    """,
    permission: "feedback:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/feedback-clusters/:id/issue"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "fcl_01h455vb4pex5vsknk084sn02q",
          issue_id: "iss_01h455vb4pex5vsknk084sn02q"
        },
        output: Item.example(%{issue_id: "iss_01h455vb4pex5vsknk084sn02q"}),
        note: "link to an issue"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {old, new}} <-
           Clusters.link_issue(opts[:target].env_id, input.id, input.issue_id),
         do: {:ok, Clusters.render(new), %{issue_id: [old.issue_id, new.issue_id]}}
  end
end
