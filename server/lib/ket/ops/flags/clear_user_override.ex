defmodule Ket.Ops.Flags.ClearUserOverride do
  @moduledoc "Op `flags.clear_user_override` (05 §10.4, OD-53); synced after the commit like `flags.set_user_override`."

  alias Ket.Flags.Overrides
  alias Ket.Ops.Flags.{Definition, OverrideView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsClearUserOverrideInput",
      type: :object,
      properties:
        Map.merge(OverrideView.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: Definition.key_property()
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.clear_user_override",
    summary: "Remove one user's override of a flag",
    description: """
    Removes the per-user override of the flag for the user (app_user_id, or user_id usr_...) in this
    environment; the user is evaluated by the flag's rules again. Clearing a missing override succeeds without an
    audit row (not_found when the flag does not exist either). Audited (old variant -> nil); scripts'
    ctx.user.flags.clear runs this Op.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: OverrideView,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/overrides/clear"},
    risk: :write,
    toolset: :flags,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          app_user_id: "u_42"
        },
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          flag_key: "new-checkout",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          variant: nil,
          source: nil,
          set_at: nil,
          expires_at: nil
        },
        note: "back to the rules"
      }
    ]

  # the shard write runs before the audit transaction opens (`Ket.Ops.Flags.SetUserOverride`)
  @impl true
  def prepare(_actor, input, opts),
    do: with({:ok, w} <- clear(input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    user = OverrideView.user(input)

    with {:ok, {usr, old}} <- written(input, opts) do
      view = OverrideView.render(env_id, input.key, usr, nil)

      if old do
        OverrideView.sync_after_commit(actor, env_id, user)

        {:ok, view,
         %{
           flag_key: input.key,
           user_id: [nil, usr],
           variant: [old["variant"], nil],
           expires_at: [old["expiresAt"], nil]
         }}
      else
        {:ok, view, :unchanged}
      end
    end
  end

  defp written(input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> clear(input, opts)
    end
  end

  defp clear(input, opts) do
    env_id = opts[:target].env_id
    user = OverrideView.user(input)

    with {:ok, usr} <- Overrides.user_id(env_id, user),
         {:ok, old} <- Overrides.clear(env_id, input.key, user, timeout: opts[:timeout]),
         do: {:ok, {usr, old}}
  end
end
