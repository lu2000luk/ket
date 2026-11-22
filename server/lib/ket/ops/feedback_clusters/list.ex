defmodule Ket.Ops.FeedbackClusters.List do
  @moduledoc "Op `feedback_clusters.list` (06 §3.4, §7): an environment's feedback clusters."

  alias Ket.Feedback.Clusters
  alias Ket.Ops.FeedbackClusters.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackClustersListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(open closed merged)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackClustersListOutput",
      type: :object,
      properties: %{clusters: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "feedback_clusters.list",
    summary: "List feedback clusters",
    description: """
    Lists the environment's feedback clusters, newest first (default 50, at most 200; pass `next` as `after`).
    Clusters come from AI triage (feedback_settings ai_triage on, an embeddings model alias): feedback whose text
    embedding is close to a cluster's centroid joins it, and a nightly pass merges near-identical clusters. Each has
    a generated title and summary (editable), size, status (open, closed, merged; merged ones are left out unless
    status=merged is asked for) and an optional linked issue. List a cluster's feedback with feedback.list
    cluster_id.
    """,
    permission: "feedback:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/feedback-clusters"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{clusters: [Item.example()], next: nil},
        note: "the newest cluster"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:status, :limit, :after])

    with {:ok, {rows, next}} <- Clusters.list(opts[:target].env_id, filters),
         do: {:ok, %{clusters: Enum.map(rows, &Clusters.render/1), next: next}}
  end
end
