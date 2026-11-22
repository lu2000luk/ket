defmodule Ket.Ops.Users.Devices do
  @moduledoc "Op `users.devices` (02 §9, §15): a user's devices and OSes."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersDevicesInput",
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
      title: "UsersDevicesOutput",
      type: :object,
      properties: %{
        devices: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              device_id: %Schema{type: :string},
              first_seen: %Schema{type: :string, format: :"date-time"},
              last_seen: %Schema{type: :string, format: :"date-time"},
              event_count: %Schema{type: :integer},
              os: %Schema{type: :string, nullable: true},
              os_version: %Schema{type: :string, nullable: true},
              browser: %Schema{type: :string, nullable: true},
              device_type: %Schema{type: :string, nullable: true},
              device_model: %Schema{type: :string, nullable: true},
              app_version: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "users.devices",
    summary: "List a user's devices",
    description: """
    Lists the devices one end user (a `usr_` id; merged identities included) sent events from, latest first (at
    most 100): device id, first and last seen, event count, and the latest OS and version, browser, device type
    and model, and app version seen on it.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/devices"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          devices: [
            %{
              device_id: "0190f6a0-2222-7000-8000-000000000001",
              first_seen: "2026-02-01T10:00:00.000Z",
              last_seen: "2026-03-01T10:00:00.000Z",
              event_count: 120,
              os: "iOS",
              os_version: "19.1",
              browser: nil,
              device_type: "mobile",
              device_model: "iPhone17,1",
              app_version: "2.1.0"
            }
          ]
        },
        note: "a user's phone"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      Read.devices(
        opts[:target].env_id,
        input.user_id,
        Schemas.read_opts(opts, op: "users.devices")
      )
end
