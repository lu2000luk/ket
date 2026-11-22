defmodule Ket.Ops.Users.KvDelete do
  @moduledoc """
  Op `users.kv_delete` (02 §15).

  The write goes through the user's shard owner in `prepare/3`, before the audit transaction opens (see
  `Ket.Ops.Users.KvSet`); the Op returns after the owner's flush (`Ket.UserKV.sync/2` after the commit).
  """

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
        output: %{key: "suggestedDiscount", value: nil, version: nil},
        note: "delete a key"
      }
    ]

  @impl true
  def prepare(actor, input, opts),
    do: with({:ok, _} <- delete(actor, input, opts), do: {:ok, Keyword.put(opts, :written, true)})

  @impl true
  def run(actor, input, opts) do
    with {:ok, _} <- if(opts[:written], do: {:ok, nil}, else: delete(actor, input, opts)) do
      sync_after_commit(opts[:target].env_id, input.user_id)
      {:ok, %{key: input.key, value: nil, version: nil}, %{input.key => ["deleted", nil]}}
    end
  end

  defp delete(actor, input, opts) do
    o = Ket.Op.params(input)

    Ket.UserKV.cas(
      actor,
      opts[:target].env_id,
      input.user_id,
      input.key,
      o[:if_match] || :any,
      :delete,
      idem: o[:idem]
    )
  end

  defp sync_after_commit(env_id, user_id),
    do: Ket.Repo.after_commit(fn -> Ket.UserKV.sync(env_id, user_id) end)
end
