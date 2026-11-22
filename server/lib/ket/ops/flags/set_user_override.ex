defmodule Ket.Ops.Flags.SetUserOverride do
  @moduledoc """
  Op `flags.set_user_override` (05 §10.4, OD-53). The write goes through the user's shard owner in `prepare/3`,
  before the audit transaction opens (as `users.kv_set`): the Op syncs it to disk after its commit.
  """

  alias Ket.Flags.Overrides
  alias Ket.Ops.Flags.{Definition, OverrideView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsSetUserOverrideInput",
      type: :object,
      properties:
        Map.merge(OverrideView.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: Definition.key_property(),
          variant: %Schema{type: :string, description: "the variant key to serve this user"},
          ttl_ms: %Schema{type: :integer, minimum: 1, description: "expiry (at most 365 days)"}
        }),
      required: [:env_id, :key, :variant],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.set_user_override",
    summary: "Serve one user a chosen variant of a flag",
    description: """
    Sets a per-user override: the user (app_user_id, or user_id usr_...) gets `variant` of the flag in this
    environment, optionally for ttl_ms. Overrides are honoured only while the flag has allow_user_overrides in
    the environment (which makes Ket evaluate it, not SDKs locally); they can be set either way. Returns the
    stored override; the audit row (flags.list_override_history) records the old and new variant and expiry.
    Calling it again changes the variant or TTL; re-setting the same variant without a TTL writes no audit row.
    Scripts' ctx.user.flags.set runs this Op.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: OverrideView,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/overrides"},
    risk: :write,
    toolset: :flags,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          app_user_id: "u_42",
          variant: "on",
          ttl_ms: 86_400_000
        },
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          flag_key: "new-checkout",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          variant: "on",
          source: "api",
          set_at: 1_772_359_200_000,
          expires_at: 1_772_445_600_000
        },
        note: "one user sees the new checkout for a day"
      }
    ]

  @impl true
  def prepare(actor, input, opts),
    do: with({:ok, w} <- write(actor, input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    user = OverrideView.user(input)

    with {:ok, {usr, old, new}} <- written(actor, input, opts) do
      OverrideView.sync_after_commit(actor, env_id, user)

      changes = %{
        flag_key: input.key,
        user_id: [nil, usr],
        variant: [old && old["variant"], new["variant"]],
        expires_at: [old && old["expiresAt"], new["expiresAt"]]
      }

      # a refresh of the same untimed override (a hook re-setting it per request) is no change
      unchanged =
        old != nil and old["variant"] == new["variant"] and old["expiresAt"] == nil and
          new["expiresAt"] == nil

      {:ok, OverrideView.render(env_id, input.key, usr, new),
       if(unchanged, do: :unchanged, else: changes)}
    end
  end

  defp written(actor, input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> write(actor, input, opts)
    end
  end

  defp write(actor, input, opts) do
    env_id = opts[:target].env_id
    user = OverrideView.user(input)

    with {:ok, usr} <- Overrides.user_id(env_id, user),
         {:ok, old, new} <-
           Overrides.set(
             env_id,
             input.key,
             user,
             input.variant,
             [ttl_ms: input.ttl_ms, timeout: opts[:timeout]],
             actor
           ),
         do: {:ok, {usr, old, new}}
  end
end
