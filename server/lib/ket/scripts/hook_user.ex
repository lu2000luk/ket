defmodule Ket.Scripts.HookUser do
  @moduledoc """
  The ctx `user` of an invocation (03 §7 `HookUser`): `id`, `appId`, `anonymousId`, `verified`, the profile cached
  at the user's shard owner (`props`, `counts`, `lastSeenAt`, `os`; `propsLoaded: false` when it is not there
  within the wait, 5 ms by default) and the per-user flag overrides (`flags`: flag key -> variant, from the
  reserved `$flags.` User Store namespace). `counts` given by the caller (the triggering event's `userTriggerCount`) win over the
  profile's. Never fails: a part that cannot be read is left at its default.
  """

  @profile_wait_ms 5

  @doc "The snapshot of the verified app user `app_id`."
  @spec verified(String.t(), String.t()) :: map()
  def verified(env_id, app_id),
    do: build(env_id, %{id: Ket.ID.derive_user(env_id, :app_user, app_id), app_id: app_id})

  @doc """
  The snapshot of user `id` (a `usr_` id). `who`: `app_id`, `anonymous_id` (nil by default), `verified` (default
  true), `counts` (merged over the profile's). `opts`: `:profile_wait_ms`.
  """
  @spec build(String.t(), map(), keyword()) :: map()
  def build(env_id, %{id: id} = who, opts \\ []) do
    base = %{
      id: id,
      appId: who[:app_id],
      anonymousId: who[:anonymous_id],
      verified: Map.get(who, :verified, true),
      props: %{},
      propsLoaded: false,
      counts: %{},
      devices: [],
      os: [],
      flags: overrides(env_id, id)
    }

    user = Map.merge(base, profile(env_id, id, opts[:profile_wait_ms] || @profile_wait_ms))
    Map.update!(user, :counts, &Map.merge(&1, who[:counts] || %{}))
  end

  defp profile(env_id, id, wait) do
    case Ket.Shard.user_profile(env_id, id, timeout: wait) do
      {:ok, p} ->
        %{
          props: Map.get(p, :props) || %{},
          propsLoaded: true,
          counts: Map.get(p, :event_counts) || %{},
          lastSeenAt: Map.get(p, :last_seen),
          # `[]` until the profile source provides the platforms (02 §9.7)
          os: script_os(Map.get(p, :os) || [])
        }

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  @doc """
  The `os` list of a profile (`Ket.Query.Platforms.entries/1` maps: snake_case keys, `DateTime` uses) in the script
  shape `UserOs` (03 §7): camelCase keys, uses as epoch ms.
  """
  @spec script_os([map()]) :: [map()]
  def script_os(entries) do
    for e <- entries do
      c = e.associated_client

      %{
        name: e.name,
        type: e.type,
        lastUse: ms(e.last_use),
        firstUse: ms(e.first_use),
        eventCount: e.event_count,
        osVersion: e.os_version,
        associatedClient: %{
          kind: c.kind,
          lib: c.lib,
          libVersion: c.lib_version,
          browser: c.browser,
          browserVersion: c.browser_version,
          appVersion: c.app_version,
          deviceModel: c.device_model
        }
      }
    end
  end

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
  defp ms(n), do: n

  defp overrides(env_id, id) do
    case Ket.UserKV.list(env_id, id, "$flags.") do
      {:ok, entries} ->
        now = System.os_time(:millisecond)

        for %{key: "$flags." <> flag, value: %{"variant" => v} = o} <- entries,
            is_binary(v),
            o["expiresAt"] == nil or o["expiresAt"] > now,
            into: %{},
            do: {flag, v}

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end
end
