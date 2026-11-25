defmodule Ket.Ops.Users.KvIncr do
  @moduledoc """
  Op `users.kv_incr` (02 §15, R-3): the app-API form of the bridge op `user.kv.incr`. Like `users.kv_set`, the write
  goes through the user's shard owner in `prepare/3`, before the audit transaction opens.
  """

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvIncrInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        by: %Schema{type: :number, description: "the amount to add (default 1; may be negative)"},
        ttl_ms: %Schema{type: :integer, minimum: 1},
        idem: %Schema{type: :string, maxLength: 200}
      },
      required: [:env_id, :user_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "users.kv_incr",
    summary: "Add to a number in a user's User Store",
    description: """
    Atomically adds `by` (default 1, may be negative) to the number at a User Store key; a missing key counts as 0.
    Fails with `invalid_input` when the stored value is not a number. `ttl_ms` sets an expiry, `idem` an idempotency
    key: a retry with the same key adds nothing twice. Keys starting with `$` are reserved for Ket.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Users.KvEntry,
    http: {:post, "/api/v1/environments/:env_id/users/:user_id/kv/:key/incr"},
    risk: :write,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "checkouts",
          by: 1,
          idem: "order-1042"
        },
        output: %{key: "checkouts", value: 4, version: 7},
        note: "count a checkout once per order"
      }
    ]

  @impl true
  def prepare(actor, input, opts),
    do: with({:ok, r} <- write(actor, input, opts), do: {:ok, Keyword.put(opts, :written, r)})

  @impl true
  def run(actor, input, opts) do
    with {:ok, r} <- written(actor, input, opts) do
      env_id = opts[:target].env_id
      Ket.Repo.after_commit(fn -> Ket.UserKV.sync(env_id, input.user_id) end)

      {:ok, %{key: input.key, value: r.value, version: r.version},
       %{input.key => [nil, r.version]}}
    end
  end

  defp written(actor, input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, r} -> {:ok, r}
      :error -> write(actor, input, opts)
    end
  end

  defp write(actor, input, opts) do
    o = Ket.Op.params(input)

    Ket.UserKV.incr(actor, opts[:target].env_id, input.user_id, input.key, by(o[:by]),
      ttl_ms: o[:ttl_ms],
      idem: o[:idem]
    )
  end

  # the `number` cast turns 5 into 5.0: keep whole amounts integers, so an integer counter stays one
  defp by(nil), do: 1
  defp by(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp by(n), do: n
end
