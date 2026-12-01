defmodule Ket.Ops.Users.Get do
  @moduledoc "Op `users.get` (02 §15): one user's profile."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`); merged ids resolve"}
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UserProfile",
      type: :object,
      properties:
        Map.merge(Schemas.summary_props(), %{
          initial_referring_domain: %Schema{type: :string, nullable: true},
          initial_utm_source: %Schema{type: :string, nullable: true},
          merged_ids: %Schema{
            type: :array,
            description: "ids merged into this user (at most 100)",
            items: %Schema{
              type: :object,
              properties: %{
                user_id: %Schema{type: :string},
                distinct_id: %Schema{type: :string, nullable: true},
                reason: %Schema{type: :string},
                merged_at: %Schema{type: :string, format: :"date-time"}
              }
            }
          },
          distinct_ids: %Schema{
            type: :array,
            description: "distinct ids seen on the user's events, latest first (at most 100)",
            items: %Schema{
              type: :object,
              properties: %{
                distinct_id: %Schema{type: :string},
                first_seen: %Schema{type: :string, format: :"date-time"},
                last_seen: %Schema{type: :string, format: :"date-time"},
                event_count: %Schema{type: :integer}
              }
            }
          }
        })
    })
  end

  use Ket.Op,
    name: "users.get",
    summary: "Get a user's profile",
    description: """
    Reads one end user (a `usr_` id; a merged-away id resolves to its canonical user): first and last seen,
    non-bot event count, latest app user id, latest non-empty country and app version, the `os` list (one entry per
    OS name such as android, ios, win32, macos, linux or server: type mobile / desktop / server / other, last use,
    OS version and the associated browser, app or server SDK with its versions and device model; `last_os` is the
    deprecated latest raw OS string), first referring domain and UTM source,
    current properties, the ids merged into it (with the distinct id and reason) and the distinct ids seen on its
    events. not_found when the user has no events and no properties. Without pii:read, PII-tagged property values
    are "[pii]". Devices, event counts and events have their own Ops (users.devices, users.event_counts,
    users.timeline).
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id"},
    risk: :read,
    toolset: :users,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          app_user_id: "42",
          first_seen: "2026-02-01T10:00:00.000Z",
          last_seen: "2026-03-01T10:00:00.000Z",
          event_count: 340,
          country: "DE",
          os: Schemas.example_os(),
          last_os: "iOS",
          app_version: "2.1.0",
          initial_referring_domain: "news.example.com",
          initial_utm_source: nil,
          properties: %{"plan" => "pro"},
          merged_ids: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02r",
              distinct_id: "anon-7",
              reason: "identify",
              merged_at: "2026-02-01T10:05:00.000Z"
            }
          ],
          distinct_ids: [
            %{
              distinct_id: "42",
              first_seen: "2026-02-01T10:05:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z",
              event_count: 300
            }
          ]
        },
        note: "an identified user who was anonymous before sign-up"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      Read.get(
        opts[:target].env_id,
        input.user_id,
        Schemas.read_opts(opts, op: "users.get")
      )
end
