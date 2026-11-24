defmodule Ket.Ops.Issues.Link do
  @moduledoc "Op `issues.link` (06 §1): link an issue to an external tracker (GitHub, Linear, Jira)."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.IssueView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesLinkInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`iss_` id"},
        url: %Schema{
          type: :string,
          maxLength: 2000,
          description: "http(s) URL of the tracker item"
        },
        provider: %Schema{type: :string, enum: ~w(github linear jira other)},
        title: %Schema{type: :string, maxLength: 200},
        remove: %Schema{type: :boolean, description: "true removes the link with this url"}
      },
      required: [:env_id, :id, :url],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "issues.link",
    summary: "Link a crash issue to a tracker item",
    description: """
    Adds an external tracker link (GitHub issue or PR, Linear issue, Jira ticket, any other URL) to the issue, or
    removes it with remove: true. provider defaults from the host (github.com, linear.app, *.atlassian.net). At
    most 20 links per issue; adding a URL again replaces its title. Ket does not call the tracker.
    """,
    permission: "issues:write",
    scope: :environment,
    input: Input,
    output: IssueView,
    http: {:post, "/api/v1/environments/:env_id/issues/:id/links"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "iss_01h455vb4pex5vsknk084sn02q",
          url: "https://github.com/acme/web/issues/482"
        },
        output:
          Map.put(IssueView.example(), :links, [
            %{
              "url" => "https://github.com/acme/web/issues/482",
              "provider" => "github",
              "title" => nil,
              "added_at" => "2026-11-21T10:00:00Z"
            }
          ]),
        note: "link a GitHub issue"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, issue} <-
           Issues.link(target.env_id, input.id, Ket.Op.params(input), Issues.actor(actor)) do
      {:ok, IssueView.render(issue, target), %{links: [nil, issue.links]}}
    end
  end
end
