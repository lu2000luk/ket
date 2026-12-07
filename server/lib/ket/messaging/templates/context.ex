defmodule Ket.Messaging.Templates.Context do
  @moduledoc """
  The variables a template sees (05 §11.5.2): what a JS script's ctx has about the recipient, built by the script
  ctx builder (`Ket.Scripts.HookUser` for `user`, `Ket.ConfigVars.snapshot/1` for `config`, as
  `Ket.Scripts.Dispatch` assembles them), so names and shapes match 03 §7. Script-ctx objects keep their camelCase
  names; Ket's helpers under `ket` are snake_case. The result is plain JSON (string keys, ISO 8601 times).

  Not exposed: secrets, other users, connectors, events other than the trigger, AI calls, KV keys outside
  `vars_schema.kv` (and never `$`-reserved ones), invocation internals.

  `build/2` input: `env_id`, `user_id` and optionally `profile` (props the caller already has), `event`
  (`%{name, ts, props}`), `vars`, `nodes`, `journey`, `offer`, `list` (the recipient's audience list columns,
  `list.<column>`, #417), `message`, `locale`, `now`, `flags` (keys the template references), `vars_schema`.
  """
  alias Ket.Flags.Snapshot
  alias Ket.Messaging.{Links, Settings}
  alias Ket.Scripts.HookUser

  @roots ~w(user traits event vars nodes journey flags offers offer list project env config message ket locale now tz)

  @doc "The top-level names of the namespace."
  def roots, do: @roots

  @doc "The `ket.*` helper names."
  def ket_keys, do: ~w(unsubscribe_url preferences_url postal_address referral_url)

  @doc "Builds the namespace for one recipient."
  @spec build(map(), keyword()) :: map()
  def build(%{env_id: env_id, user_id: user_id} = i, opts \\ []) do
    now = i[:now] || DateTime.utc_now()
    env = Ket.Tenancy.get_environment(env_id)
    project = env && Ket.Tenancy.get_project(env.project_id)

    hook_user = hook_user(env_id, user_id, opts[:hook_user])

    props = props(i[:profile], hook_user)
    tz = props["$timezone"] || tz_of(project)
    message = i[:message] || %{}

    i
    |> Map.take([:event, :journey, :offer, :list, :locale])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> Map.merge(%{
      "user" => user(hook_user, props, i, i[:vars_schema] || %{}),
      "traits" => traits(props, i[:profile], tz),
      "vars" => i[:vars] || %{},
      "nodes" => i[:nodes] || %{},
      "flags" => flags(env_id, user_id, props, i[:flags] || []),
      "offers" => offers(env_id, user_id, now),
      "project" => project_view(project),
      "env" => env_view(env),
      "config" => config(env_id),
      "message" => message,
      "ket" => ket(env, user_id, now, message["topic"], i[:delivery_id]),
      "now" => DateTime.to_iso8601(now),
      "tz" => tz
    })
    |> then(
      &Map.merge(
        %{"event" => nil, "journey" => nil, "offer" => nil, "list" => %{}, "locale" => nil},
        &1
      )
    )
    |> plain()
  end

  defp hook_user(_env_id, _user_id, false), do: %{}
  defp hook_user(env_id, user_id, _), do: HookUser.build(env_id, %{id: user_id})

  defp env_view(nil), do: nil
  defp env_view(env), do: %{"id" => env.id, "slug" => env.slug, "kind" => to_string(env.kind)}

  defp props(%{} = profile, hook_user) do
    given = profile[:props] || profile["props"] || profile[:properties] || profile["properties"]
    if is_map(given) and given != %{}, do: given, else: Map.get(hook_user, :props, %{})
  end

  defp props(_profile, hook_user), do: Map.get(hook_user, :props, %{})

  defp user(hu, props, i, schema) do
    trigger = get_in(i, [:event, "name"]) || get_in(i, [:event, :name])
    wanted = [trigger | List.wrap(schema["event_counts"])]
    counts = hu |> Map.get(:counts, %{}) |> Map.take(Enum.filter(wanted, &is_binary/1))

    %{
      "id" => i.user_id,
      "appId" => hu[:appId],
      "anonymousId" => hu[:anonymousId],
      "verified" => Map.get(hu, :verified, true),
      "createdAt" => props["$created_at"] || props["created_at"],
      "lastSeenAt" => hu[:lastSeenAt],
      "props" => props,
      "counts" => counts,
      "devices" => Map.get(hu, :devices, []),
      "cohorts" => cohorts(i.env_id, i.user_id),
      "kv" => kv(i.env_id, i.user_id, List.wrap(schema["kv"]))
    }
  end

  defp traits(props, profile, tz) do
    country =
      (is_map(profile) && (profile[:country] || profile["country"])) || props["$geo_country"]

    %{
      "locale" => props["$locale"] || props["locale"],
      "timezone" => tz,
      "country" => country,
      "lifecycle" => props["$lifecycle"],
      "initialUtm" => utm(props, "$initial_utm_"),
      "latestUtm" => utm(props, "$utm_")
    }
  end

  defp utm(props, prefix) do
    m =
      for k <- ~w(source medium campaign term content),
          v = props[prefix <> k],
          v != nil,
          into: %{},
          do: {k, v}

    if m == %{}, do: nil, else: m
  end

  defp cohorts(env_id, user_id) do
    case Ket.Shard.user_profile(env_id, user_id, timeout: 5) do
      {:ok, p} -> p |> Map.get(:cohorts) |> List.wrap() |> Enum.map(&to_string/1)
      _ -> []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  # only allowlisted keys, never `$`-reserved ones
  defp kv(_env_id, _user_id, []), do: %{}

  defp kv(env_id, user_id, keys) do
    keys = Enum.filter(keys, &(is_binary(&1) and not String.starts_with?(&1, "$")))

    case Ket.UserKV.list(env_id, user_id, "") do
      {:ok, entries} -> for %{key: k, value: v} <- entries, k in keys, into: %{}, do: {k, v}
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  # only the flags the template references are evaluated (server locality allowed)
  defp flags(_env_id, _user_id, _props, []), do: %{}

  defp flags(env_id, user_id, props, keys) do
    user = %{"id" => user_id, "props" => props, "verified" => true}

    case Snapshot.evaluate_all(env_id, %{"user" => user}, keys: keys, trusted: true) do
      {:ok, _version, results} when is_map(results) ->
        Map.new(results, fn {k, r} -> {k, r.value} end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  # active grants of the reserved `$offer.` namespace (05 §11.7)
  defp offers(env_id, user_id, now) do
    now_ms = DateTime.to_unix(now, :millisecond)

    case Ket.UserKV.list(env_id, user_id, "$offer.") do
      {:ok, entries} ->
        for %{key: "$offer." <> key, value: %{} = g} <- entries,
            g["redeemedAt"] == nil,
            g["expiresAt"] == nil or g["expiresAt"] > now_ms,
            into: %{},
            do: {key, Map.take(g, ~w(value kind expiresAt))}

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  defp config(env_id) do
    case Ket.ConfigVars.snapshot(env_id) do
      %{vars: vars} -> vars
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp ket(nil, _user_id, _now, _topic, _dlv), do: %{}

  # the delivery being rendered rides in both links, so an opt-out attributes to it (22 §6.1)
  defp ket(env, user_id, now, topic, dlv) do
    %{
      "unsubscribe_url" => Links.user_url(:unsubscribe, env.id, user_id, now, topic, dlv),
      "preferences_url" => Links.user_url(:preferences, env.id, user_id, now, nil, dlv),
      "postal_address" => Settings.get(env)["postal_address"],
      "referral_url" => nil
    }
  end

  defp project_view(nil), do: nil

  defp project_view(p),
    do: %{"id" => p.id, "slug" => p.slug, "name" => p.name, "timezone" => tz_of(p)}

  defp tz_of(%{timezone: "UTC"}), do: "Etc/UTC"
  defp tz_of(%{timezone: tz}) when is_binary(tz), do: tz
  defp tz_of(_project), do: "Etc/UTC"

  # JSON shapes only: string keys, ISO 8601 times (the Liquid matcher reads plain maps and lists)
  defp plain(m), do: m |> Jason.encode!() |> Jason.decode!()
end
