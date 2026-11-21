defmodule Ket.Ops.Users.KvGet do
  @moduledoc "Op `users.kv_get` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200}
      },
      required: [:env_id, :user_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "users.kv_get",
    summary: "Read a user's User Store key",
    description: """
    Reads one User Store (per-user key/value) entry: value, version and expiry. The value and version are null when
    the key does not exist or has expired. Reserved `$` keys can be read.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Users.KvEntry,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/kv/:key"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "suggestedDiscount"
        },
        output: %{key: "suggestedDiscount", value: 10, version: 4, expires_at: nil},
        note: "read one key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, entry} <- Ket.UserKV.get(opts[:target].env_id, input.user_id, input.key) do
      {:ok, entry || %{key: input.key, value: nil, version: nil, expires_at: nil}}
    end
  end
end
