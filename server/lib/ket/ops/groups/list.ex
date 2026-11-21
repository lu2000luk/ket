defmodule Ket.Ops.Groups.List do
  @moduledoc "Op `groups.list` (07 §3.3): one page of a type's groups by last seen."

  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Vocab

    OpenApiSpex.schema(%{
      title: "GroupsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        group_type: %Schema{type: :string, minLength: 1, maxLength: 64},
        properties: %Schema{
          type: :array,
          maxItems: 20,
          description: "group property filters, all must match",
          items: %Schema{
            type: :object,
            properties: %{
              prop: %Schema{type: :string, minLength: 1, maxLength: 200},
              op: %Schema{type: :string, enum: Vocab.ops()},
              value: %Schema{nullable: true}
            },
            required: [:prop, :op],
            additionalProperties: false
          }
        },
        search: %Schema{type: :string, minLength: 1, maxLength: 200, description: "key contains"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, maxLength: 512, description: "`next` of the previous page"}
      },
      required: [:env_id, :group_type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsListOutput",
      type: :object,
      properties: %{
        groups: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              group_type: %Schema{type: :string},
              group_key: %Schema{type: :string},
              first_seen: %Schema{type: :string, format: :"date-time"},
              last_seen: %Schema{type: :string, format: :"date-time"},
              event_count: %Schema{type: :integer},
              users: %Schema{type: :integer, description: "distinct ids, not merged"},
              properties: %Schema{type: :object, additionalProperties: true}
            }
          }
        },
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "groups.list",
    summary: "List a type's groups",
    description: """
    Lists the groups of one type (for example companies) in the environment, most recently active first:
    first and last seen, event count and users (distinct ids, not merged) of their non-bot events, and their
    current properties. `properties` filters by group property (`insights.query` filter ops, all must match),
    `search` by key substring (any case). `limit` per page (default 100, at most 1000); pass `next` as `after`
    for the following page (null at the end). Groups appear once an event names them.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/groups/:group_type/search"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", group_type: "company"},
        output: %{
          groups: [
            %{
              group_type: "company",
              group_key: "acme",
              event_count: 340,
              users: 12,
              first_seen: "2026-02-01T10:00:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z",
              properties: %{"plan" => "pro"}
            }
          ],
          next: nil
        },
        note: "companies by last activity"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          group_type: "company",
          properties: [%{prop: "plan", op: "eq", value: "pro"}]
        },
        output: %{
          groups: [
            %{
              group_type: "company",
              group_key: "acme",
              event_count: 340,
              users: 12,
              first_seen: "2026-02-01T10:00:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z",
              properties: %{"plan" => "pro"}
            }
          ],
          next: nil
        },
        note: "companies on the pro plan"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    Ket.Groups.list(target.env_id, target.project_id, input.group_type,
      properties: input.properties,
      search: input.search,
      limit: input.limit,
      after: input.after,
      conn: opts[:conn],
      canon_fn: opts[:canon_fn] || "ket_canon",
      database: Query.database()
    )
  end
end
