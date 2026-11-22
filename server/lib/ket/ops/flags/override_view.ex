defmodule Ket.Ops.Flags.OverrideView do
  @moduledoc false
  # shared input properties and output schema of the per-user override Ops (05 §10.4)
  require OpenApiSpex
  alias Ket.Flags.{Overrides, Store}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "FlagUserOverride",
    type: :object,
    properties: %{
      id: %Schema{type: :string, nullable: true, description: "the flag's `flg_` id"},
      flag_key: %Schema{type: :string},
      user_id: %Schema{type: :string, description: "the user's `usr_` id"},
      variant: %Schema{type: :string, nullable: true, description: "nil: no override"},
      source: %Schema{
        type: :string,
        nullable: true,
        description: "who set it: member:mem_..., api:key_..., script:scv_..."
      },
      set_at: %Schema{type: :integer, nullable: true, description: "epoch ms"},
      expires_at: %Schema{
        type: :integer,
        nullable: true,
        description: "epoch ms; nil = no expiry"
      },
      ignored: %Schema{
        type: :boolean,
        description: "true: evaluation does not serve this override"
      },
      ignored_reason: %Schema{
        type: :string,
        nullable: true,
        enum: [
          "flag_missing",
          "archived",
          "variant_missing",
          "overrides_disabled",
          "flag_disabled"
        ],
        description: "why it is ignored; overrides_disabled: allow_user_overrides is off here"
      },
      flag_name: %Schema{type: :string, nullable: true},
      variants: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the flag's variant keys (the editor's choices)"
      },
      allow_user_overrides: %Schema{type: :boolean}
    }
  })

  @doc false
  def user_properties,
    do: %{
      app_user_id: %Schema{
        type: :string,
        maxLength: 256,
        description: "the app's user id (context user.appId)"
      },
      user_id: %Schema{type: :string, description: "or the user's `usr_` id"}
    }

  @doc false
  def user(input),
    do: input |> Map.take([:app_user_id, :user_id]) |> Map.reject(&is_nil(elem(&1, 1)))

  @doc false
  # a script's write is not fsynced: a sync hook (20-50 ms deadline) cannot wait for the durable flush, and the
  # owner flushes on its interval like any script kv write
  def sync_after_commit(%Ket.Actor{kind: :script}, _env_id, _user), do: :ok

  def sync_after_commit(_actor, env_id, user),
    do: Ket.Repo.after_commit(fn -> Overrides.sync(env_id, user) end)

  @doc false
  def render(env_id, key, user_id, v) do
    v = v || %{}

    %{
      id: flag_id(env_id, key),
      flag_key: key,
      user_id: user_id,
      variant: v["variant"],
      source: v["source"],
      set_at: v["setAt"],
      expires_at: v["expiresAt"]
    }
  end

  # the flag's id, also the audit row's resource_id
  defp flag_id(env_id, key) do
    case Store.get(env_id, key) do
      {:ok, f} -> f.id
      _ -> nil
    end
  end
end
