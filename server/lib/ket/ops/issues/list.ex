defmodule Ket.Ops.Issues.List do
  @moduledoc "Op `issues.list` (06 §2.13): the environment's crash issues."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Insights.Query
  alias Ket.Ops.Issues.IssueView
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(unresolved resolved ignored)},
          substatus: %Schema{type: :string, enum: ~w(new ongoing regressed escalating)},
          level: %Schema{type: :string, enum: ~w(debug info warning error fatal)},
          assignee: %Schema{type: :string, maxLength: 64, description: "mem_ id, `me` or `none`"},
          priority_min: %Schema{type: :integer, minimum: 1, maximum: 5},
          release: %Schema{type: :string, maxLength: 200, description: "seen in this release"},
          first_release: %Schema{
            type: :string,
            maxLength: 200,
            description: "first seen in this release (new in it)"
          },
          client_id: %Schema{
            type: :string,
            maxLength: 64,
            description: "seen from this client (`cli_`)"
          },
          query: %Schema{
            type: :string,
            maxLength: 500,
            description:
              "is:<status|substatus|assigned|unassigned> release:<v> tag:<k=v> assigned:<mem_|me> level:<l> text"
          },
          sort: %Schema{type: :string, enum: ~w(last_seen first_seen times_seen priority)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesListOutput",
      type: :object,
      properties: %{
        issues: %Schema{type: :array, items: IssueView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "issues.list",
    summary: "List crash issues",
    description: """
    Lists the environment's crash issues (grouped crashes), most recently seen first (sort: last_seen, first_seen,
    times_seen, priority). Without a status filter only unresolved issues are listed. Filters: status, substatus
    (new, ongoing, regressed), level, assignee (mem_ id, me, none), priority_min (effective priority 1..5),
    release and client_id (issues with occurrences there in the last 90 days), first_release (issues new in that
    release), and query: is:resolved, is:regressed, is:unassigned, release:web@1.4.2, tag:route=/checkout,
    assigned:me, level:fatal plus free text matched against title and culprit. Issue sparklines: issues.trends. Merged issues are hidden. Paged with limit/after.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/issues"},
    risk: :read,
    toolset: :crashes,
    core: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "is:unresolved level:fatal",
          limit: 1
        },
        output: %{issues: [IssueView.example()], next: nil},
        note: "unresolved fatal issues"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Ket.Op.params(input)
    member = if actor.kind in [:member, :mcp, :agent], do: actor.on_behalf_of || actor.id

    with {:ok, {issues, next}} <-
           Issues.list(
             target.env_id,
             params,
             [member_id: member, database: Query.database()] ++ Keyword.take(opts, [:conn])
           ) do
      slug = IssueView.slug(target)
      {:ok, %{issues: Enum.map(issues, &Issues.view(&1, slug)), next: next}}
    end
  end
end
