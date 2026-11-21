defmodule Ket.Ops.Users.KvDelete do
  @moduledoc "Op `users.kv_delete` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvDeleteInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        if_match: %Schema{type: :integer, minimum: 1, description: "required current version"},
        idem: %Schema{type: :string, maxLength: 200}
      },
      required: [:env_id, :user_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "users.kv_delete",
    summary: "Delete a user's User Store key",
    description: """
    Deletes a User Store key; a key that does not exist is not an error. `if_match` is the version the key must
    have, `idem` an idempotency key. Keys starting with `$` are reserved for Ket and rejected.
    """,
    permission: "users:delete",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Users.KvEntry,
    http: {:delete, "/api/v1/environments/:env_id/users/:user_id/kv/:key"},
    risk: :destructive,
    toolset: :users,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "suggestedDiscount"
        },
        note: "delete a key"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    o = Ket.Op.params(input)

    with {:ok, _} <-
           Ket.UserKV.cas(
             actor,
             opts[:target].env_id,
             input.user_id,
             input.key,
             o[:if_match] || :any,
             :delete,
             idem: o[:idem]
           ) do
      {:ok, %{key: input.key, value: nil, version: nil}, %{input.key => ["deleted", nil]}}
    end
  end
end
