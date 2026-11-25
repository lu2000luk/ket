defmodule Ket.Ops.Issues.Update do
  @moduledoc "Op `issues.update` (06 §2.7.1, §2.13): status, resolution, ignore, assignee, priority override."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.{Changes, IssueView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesUpdateInput",
      type: :object,
      properties:
        Map.merge(Changes.fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`iss_` id"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "issues.update",
    summary: "Change a crash issue's status, assignee or priority",
    description: """
    Changes one issue. status resolved with resolution {mode: now} (regresses on a new occurrence after 60 s),
    {mode: in_release, release} (regresses on an occurrence from a newer release) or {mode: in_next_release}
    (regresses on a release newer than the issue's current one). status ignored with ignore {mode: forever,
    until_count + count, until_users + count (optional window_s), until_date + until}; ignored issues still record
    occurrences but are hidden and do not alert. status unresolved reopens. assignee: member id or email (null
    unassigns); priority_override 1..5 (5 = most urgent, null clears). Each change is an activity entry.
    """,
    permission: "issues:write",
    scope: :environment,
    input: Input,
    output: IssueView,
    http: {:patch, "/api/v1/environments/:env_id/issues/:id"},
    risk: :write,
    toolset: :crashes,
    core: true,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "iss_01h455vb4pex5vsknk084sn02q",
          status: "resolved",
          resolution: %{mode: "in_release", release: "web@1.4.3"}
        },
        output:
          Map.merge(IssueView.example(), %{
            status: "resolved",
            resolution: %{"mode" => "in_release", "release" => "web@1.4.3"},
            resolved_at: "2026-11-21T10:00:00.000Z"
          }),
        note: "resolve in a release"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Changes.params(input, opts)

    with {:ok, issue, changes} <-
           Issues.update(target.env_id, target, input.id, params, Issues.actor(actor)) do
      {:ok, IssueView.render(issue, target), if(changes == %{}, do: :unchanged, else: changes)}
    end
  end
end
