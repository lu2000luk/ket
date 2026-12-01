defmodule Ket.Ops.Users.List do
  @moduledoc "Op `users.list` (02 §15, 07 `users.search`): one page of an environment's users by last seen."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        filters:
          Schemas.filters(
            "scope user (a user property, or `$os_name` / `$os_type` over the user's platforms) or cohort " <>
              "(in / nin a `coh_` id), all must match"
          ),
        search: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description:
            "app user id (contains), exact anonymous / app user id or `usr_` id, email or name"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, maxLength: 512, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersListOutput",
      type: :object,
      properties: %{
        users: %Schema{
          type: :array,
          items: %Schema{type: :object, properties: Schemas.summary_props()}
        },
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  @example %{
    user_id: "usr_01h455vb4pex5vsknk084sn02q",
    app_user_id: "42",
    first_seen: "2026-02-01T10:00:00.000Z",
    last_seen: "2026-03-01T10:00:00.000Z",
    event_count: 340,
    country: "DE",
    os: Schemas.example_os(),
    last_os: "iOS",
    app_version: "2.1.0",
    properties: %{"plan" => "pro"}
  }

  use Ket.Op,
    name: "users.list",
    summary: "List or search users",
    description: """
    Lists the environment's end users, most recently active first, as canonical `usr_` ids (merged identities
    count once): first and last seen, non-bot event count, latest app user id, latest non-empty country and app
    version, the `os` list (one entry per OS name: name, type mobile / desktop / server / other, last use and the
    associated browser, app or server SDK), and their current properties. `filters` keep users by user property
    (any insight filter operator; `$os_name` such as android and `$os_type` such as desktop match any of the
    user's platforms) or cohort membership (scope cohort, op in or nin, value a `coh_` id); all must match.
    `search` finds a user by app user id (substring, any case), exact anonymous or app user id, `usr_` id, or the email / name properties. `limit`
    per page (default 100, at most 1000); pass `next` as `after` for the following page (null at the end).
    Without pii:read, PII-tagged property values are "[pii]".
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/users/search"},
    risk: :read,
    toolset: :users,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{users: [@example], next: nil},
        note: "latest active users"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          filters: [%{scope: "user", prop: "plan", op: "eq", value: "pro"}],
          search: "42"
        },
        output: %{users: [@example], next: nil},
        note: "pro users whose app user id contains 42"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          filters: [%{scope: "user", prop: "$os_name", op: "eq", value: "ios"}]
        },
        output: %{users: [@example], next: nil},
        note: "users who use iOS"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    Read.list(
      opts[:target].env_id,
      Schemas.read_opts(opts,
        filters: input.filters,
        search: input.search,
        limit: input.limit,
        after: input.after,
        op: "users.list"
      )
    )
  end
end
