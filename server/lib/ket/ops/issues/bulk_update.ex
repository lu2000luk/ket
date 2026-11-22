defmodule Ket.Ops.Issues.BulkUpdate do
  @moduledoc "Op `issues.bulk_update` (06 §2.13): one change over up to 1000 issues."

  alias Ket.Crashes.Issues
  alias Ket.Ops.Issues.Changes
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesBulkUpdateInput",
      type: :object,
      properties:
        Map.merge(Changes.fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          ids: %Schema{
            type: :array,
            items: %Schema{type: :string},
            minItems: 1,
            maxItems: 1000,
            description: "`iss_` ids"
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
      title: "IssuesBulkUpdateOutput",
      type: :object,
      properties: %{
        updated: %Schema{type: :array, items: %Schema{type: :string}},
        not_found: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "issues.bulk_update",
    summary: "Change many crash issues at once",
    description: """
    Applies the same change as issues.update (status with resolution or ignore, assignee, priority_override) to up
    to 1000 issues of the environment in one transaction. Ids that do not exist in the environment are returned in
    not_found; an invalid change fails the whole call. Resolving in all environments is one call per environment.
    """,
    permission: "issues:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/issues/bulk-update"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ids: ["iss_01h455vb4pex5vsknk084sn02q"],
          status: "ignored",
          ignore: %{mode: "until_count", count: 100}
        },
        output: %{updated: ["iss_01h455vb4pex5vsknk084sn02q"], not_found: []},
        note: "ignore until 100 more occurrences"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Changes.params(input, opts)

    with {:ok, r} <-
           Issues.bulk_update(target.env_id, target, input.ids, params, Issues.actor(actor)) do
      {:ok, r, %{ids: [nil, r.updated], change: [nil, params]}}
    end
  end
end
