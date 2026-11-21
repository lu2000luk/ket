defmodule Ket.Ops.Users.KvSet do
  @moduledoc "Op `users.kv_set` (02 §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvSetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        value: %Schema{description: "any JSON value, at most 16 KiB encoded"},
        if_match: %Schema{
          type: :integer,
          minimum: 0,
          description: "required current version (compare-and-set); 0: the key must not exist"
        },
        ttl_ms: %Schema{type: :integer, minimum: 1},
        idem: %Schema{type: :string, maxLength: 200}
      },
      required: [:env_id, :user_id, :key, :value],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "users.kv_set",
    summary: "Set a user's User Store key",
    description: """
    Writes a User Store value (JSON, at most 16 KiB; 1000 keys and 1 MiB per user). `if_match` is the version the key
    must have (0: it must not exist), `ttl_ms` an expiry, `idem` an idempotency key: a retry with the same key
    applies nothing twice. Keys starting with `$` are reserved for Ket and rejected.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Users.KvEntry,
    http: {:put, "/api/v1/environments/:env_id/users/:user_id/kv/:key"},
    risk: :write,
    toolset: :users,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "suggestedDiscount",
          value: 10
        },
        note: "set a value"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    o = Ket.Op.params(input)

    expect =
      case o[:if_match] do
        nil -> :any
        0 -> nil
        version -> version
      end

    with {:ok, r} <-
           Ket.UserKV.cas(
             actor,
             opts[:target].env_id,
             input.user_id,
             input.key,
             expect,
             input.value,
             ttl_ms: o[:ttl_ms],
             idem: o[:idem]
           ) do
      {:ok, %{key: input.key, value: r.value, version: r.version},
       %{input.key => [nil, r.version]}}
    end
  end
end
