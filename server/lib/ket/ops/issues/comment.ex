defmodule Ket.Ops.Issues.Comment do
  @moduledoc "Op `issues.comment` (06 §2.13): add a comment to an issue's activity."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.Activity
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesCommentInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`iss_` id"},
        text: %Schema{type: :string, minLength: 1, maxLength: 10_000}
      },
      required: [:env_id, :id, :text],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "issues.comment",
    summary: "Comment on a crash issue",
    description: """
    Adds a comment (1..10000 characters, markdown) to the issue's activity log; issues.activities lists it with the
    status changes, assignments, merges, regressions and links.
    """,
    permission: "issues:write",
    scope: :environment,
    input: Input,
    output: Activity,
    http: {:post, "/api/v1/environments/:env_id/issues/:id/comments"},
    risk: :write,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "iss_01h455vb4pex5vsknk084sn02q",
          text: "Fixed by #482"
        },
        output: Activity.example(),
        note: "a comment"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, a} <-
           Issues.comment(opts[:target].env_id, input.id, input.text, Issues.actor(actor)) do
      {:ok, Issues.activity_view(a), %{comment: [nil, a.id]}}
    end
  end
end
