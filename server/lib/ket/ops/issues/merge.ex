defmodule Ket.Ops.Issues.Merge do
  @moduledoc "Op `issues.merge` (06 §2.13): merge issues into one."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.IssueView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesMergeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "the target `iss_` id"},
        source_ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          minItems: 1,
          maxItems: 100,
          description: "issues merged into the target"
        }
      },
      required: [:env_id, :id, :source_ids],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "issues.merge",
    summary: "Merge crash issues into one",
    description: """
    Merges up to 100 source issues into the target issue of the same environment: new occurrences with the
    sources' fingerprints are grouped into the target from now on, the sources are hidden from lists (their
    merged_into_id is the target) and the target's counts include their occurrences. Unmerge is not available, so
    agents need a human confirmation.
    """,
    permission: "issues:write",
    scope: :environment,
    input: Input,
    output: IssueView,
    http: {:post, "/api/v1/environments/:env_id/issues/:id/merge"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "iss_01h455vb4pex5vsknk084sn02q",
          source_ids: ["iss_01h455vb4pex5vsknk084sn02r"]
        },
        output: Map.put(IssueView.example(), :times_seen, 57),
        note: "merge a duplicate"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, issue} <-
           Issues.merge(target.env_id, input.id, input.source_ids, Issues.actor(actor)) do
      {:ok, IssueView.render(issue, target), %{merged: [nil, input.source_ids]}}
    end
  end
end
