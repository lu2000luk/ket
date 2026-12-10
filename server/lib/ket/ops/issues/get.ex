defmodule Ket.Ops.Issues.Get do
  @moduledoc "Op `issues.get` (06 §2.13): one crash issue with exact counts."

  alias Ket.Crashes.Issues
  alias Ket.Forges.Suspects
  alias Ket.Ops.Insights.Query
  alias Ket.Ops.Issues.{IssueDetail, IssueView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`iss_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "issues.get",
    summary: "Read one crash issue",
    description: """
    Reads one crash issue: title, culprit, status and substatus, resolution or ignore condition, effective and
    automatic priority, assignee, first/last seen and release, links, and stats: exact occurrence and user counts
    in total and over the last 24 h, hourly occurrences of the last 24 h and the newest occurrence id (pass it to
    crashes.get for the full event). Counts include the issues merged into it (merged_ids). stats is null while
    ClickHouse is unavailable. suspect_commits ranks the commits of the issue's first (or regression) release
    that touched its in-app stack files, when a release source recorded them.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: IssueDetail,
    http: {:get, "/api/v1/environments/:env_id/issues/:id"},
    risk: :read,
    toolset: :crashes,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "iss_01h455vb4pex5vsknk084sn02q"},
        output:
          Map.merge(IssueView.example(), %{
            merged_ids: [],
            suspect_commits: nil,
            stats: %{
              occurrences: 42,
              users: 17,
              occurrences_24h: 5,
              users_24h: 3,
              latest_id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
              hourly: [%{hour: "2026-11-21T09:00:00Z", occurrences: 5}]
            }
          }),
        note: "one issue"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]
    ch = [database: Query.database()] ++ Keyword.take(opts, [:conn])

    with {:ok, {issue, extra}} <- Issues.get(target.env_id, input.id, ch) do
      view = Map.put(IssueView.render(issue, target), :suspect_commits, Suspects.for_issue(issue))
      {:ok, Map.merge(view, extra)}
    end
  end
end
