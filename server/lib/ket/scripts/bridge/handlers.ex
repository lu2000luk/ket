defmodule Ket.Scripts.Bridge.Handlers do
  @moduledoc false
  # Bridge op handlers backed by contexts that exist today. `call` is the invocation context (see
  # `Ket.Scripts.Bridge`); the environment always comes from it, never from `args`.
  alias Ket.Error
  alias Ket.Flags.Eval.Result
  alias Ket.Flags.Snapshot
  alias Ket.Scripts.Bridge.{Dispatch, Registry, Secrets}
  alias Ket.Scripts.FlagHook
  alias Ket.Scripts.Observe

  require Logger

  @max_lines 500
  @max_line 4_096
  @max_idem 128
  @levels %{"debug" => :debug, "info" => :info, "warn" => :warning, "error" => :error}

  # config.get (03 §4.3, §5.4 #0): `{v?}` -> `{v, vars, models, clients}` of the invocation's environment, the
  # current snapshot whatever `v` the isolate asked for (a ref miss after the isolate was re-created)
  def config_get(call, _args), do: {:ok, Ket.ConfigVars.snapshot(call.env_id)}

  def users_get(call, %{"ref" => ref}), do: profile(call, ref)
  def users_get(_call, _args), do: invalid("users.get needs ref")

  def users_get_props(call, %{"user" => user}) do
    with {:ok, p} <- profile(call, user), do: {:ok, %{props: Map.get(p, :props, %{})}}
  end

  def users_get_props(_call, _args), do: invalid("users.get_props needs user")

  def users_event_count(call, %{"user" => user, "name" => name} = args) when is_binary(name) do
    if is_nil(args["since_ms"]) do
      with {:ok, p} <- profile(call, user),
           do: {:ok, %{count: p |> Map.get(:event_counts, %{}) |> Map.get(name, 0)}}
    else
      # shortcut: counts are cumulative from the shard profile; windowed counts need the ClickHouse fallback (03 §5.4)
      unavailable("windowed event counts need ClickHouse (#27)")
    end
  end

  def users_event_count(_call, _args), do: invalid("users.event_count needs user and name")

  # a profile cached in the shard owner; a miss starts the fetch and the script retries
  defp profile(call, ref) do
    with {:ok, id} <- user_id(ref) do
      case Ket.Shard.user_profile(call.env_id, id, timeout: remaining(call)) do
        {:ok, profile} -> {:ok, profile}
        :miss -> unavailable("user profile is loading, retry")
        {:error, %Error{}} = e -> e
      end
    end
  end

  defp user_id(%{"id" => id}), do: user_id(id)
  defp user_id(%{"app_id" => _}), do: unavailable("app_id lookup needs identity resolution (#27)")

  defp user_id(id) when is_binary(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> {:ok, id}
      :error -> invalid("user must be a usr_ id")
    end
  end

  defp user_id(_), do: invalid("user must be a usr_ id or {app_id}")

  def user_kv_get(call, %{"user" => user, "keys" => keys}) when is_list(keys) do
    with {:ok, id} <- user_id(user),
         true <- Enum.all?(keys, &is_binary/1) or invalid("keys must be strings"),
         {:ok, found} <- Ket.UserKV.get_many(call.env_id, id, keys) do
      {:ok, %{values: Map.new(found, fn {k, e} -> {k, %{v: e.value, ver: e.version}} end)}}
    end
  end

  def user_kv_get(_call, _args), do: invalid("user.kv.get needs user and keys")

  # messages.send (03 §5.4 #27, 05 §11.3.1): `{template, user, channel?, vars?, event?, locale?, idem?}` runs the Op
  # as the script actor. The shim sends `idem` (`<invocation key>:<hook>:<seq>`); without one (an Elixir hook that
  # passes none) it is `<invocation>:messages.send:<this call's sequence number>`
  def messages_send(call, %{"template" => t, "user" => user} = args) when is_binary(t) do
    with {:ok, who} <- recipient(user) do
      idem =
        args["idem"] || "#{call.inv}:messages.send:#{Registry.count(call.inv, :bridge_calls, 0)}"

      input =
        args
        |> Map.take(~w(template channel vars event locale))
        |> Map.merge(who)
        |> Map.put("idempotency_key", idem)

      Dispatch.run_op("messages.send", call, input)
    end
  end

  def messages_send(_call, _args), do: invalid("messages.send needs template and user")

  defp recipient(%{"app_id" => app}) when is_binary(app), do: {:ok, %{"app_id" => app}}
  defp recipient(%{"id" => id}), do: recipient(id)

  defp recipient(id) when is_binary(id) do
    with {:ok, id} <- user_id(id), do: {:ok, %{"user_id" => id}}
  end

  defp recipient(_), do: invalid("user must be a usr_ id or {app_id}")

  # no `expect_ver` = unconditional, null = the key must not exist; value null = delete
  def user_kv_cas(call, %{"user" => user, "key" => key, "idem" => idem} = args)
      when is_binary(key) and is_binary(idem) and byte_size(idem) in 1..@max_idem do
    expect = if Map.has_key?(args, "expect_ver"), do: args["expect_ver"], else: :any
    value = if is_nil(args["value"]), do: :delete, else: args["value"]

    with {:ok, id} <- user_id(user) do
      case Ket.UserKV.cas(Dispatch.actor(call), call.env_id, id, key, expect, value,
             ttl_ms: args["ttl_ms"],
             idem: idem_key("cas", key, idem),
             timeout: remaining(call)
           ) do
        {:ok, %{version: v}} -> {:ok, %{ok: true, ver: v}}
        {:error, %Error{code: :conflict, details: d}} -> {:ok, %{ok: false, ver: d[:version]}}
        {:error, %Error{}} = e -> e
      end
    end
  end

  def user_kv_cas(_call, _args),
    do: invalid("user.kv.cas needs user, key and idem (1 to #{@max_idem} bytes)")

  def user_kv_incr(call, %{"user" => user, "key" => key, "idem" => idem} = args)
      when is_binary(key) and is_binary(idem) and byte_size(idem) in 1..@max_idem do
    with {:ok, id} <- user_id(user),
         {:ok, %{value: v, version: ver}} <-
           Ket.UserKV.incr(Dispatch.actor(call), call.env_id, id, key, Map.get(args, "by", 1),
             idem: idem_key("incr", key, idem),
             timeout: remaining(call)
           ),
         do: {:ok, %{value: v, ver: ver}}
  end

  def user_kv_incr(_call, _args),
    do: invalid("user.kv.incr needs user, key and idem (1 to #{@max_idem} bytes)")

  # computed.* (03 §5.4 #10): `{key, user?, value?, ttl_ms?, public?}`; `user` a usr_ id or {app_id}
  def computed_get(call, %{"key" => key} = args) when is_binary(key) do
    with {:ok, user} <- computed_user(call, args["user"]),
         {:ok, entry} <- Ket.Computed.get(call.env_id, key, user) do
      {:ok, if(entry, do: %{value: entry.value, version: entry.version}, else: %{})}
    end
  end

  def computed_get(_call, _args), do: invalid("computed.get needs key")

  def computed_set(call, %{"key" => key, "value" => _} = args) when is_binary(key) do
    with {:ok, user} <- computed_user(call, args["user"]),
         {:ok, entry} <-
           Ket.Computed.put(Dispatch.actor(call), call.env_id, key, args["value"],
             user_id: user,
             ttl_ms: args["ttl_ms"],
             public: args["public"]
           ),
         do: {:ok, %{version: entry.version}}
  end

  def computed_set(_call, _args), do: invalid("computed.set needs key and value")

  def computed_delete(call, %{"key" => key} = args) when is_binary(key) do
    with {:ok, user} <- computed_user(call, args["user"]),
         {:ok, deleted} <-
           Ket.Computed.delete(Dispatch.actor(call), call.env_id, key, user_id: user),
         do: {:ok, %{deleted: deleted}}
  end

  def computed_delete(_call, _args), do: invalid("computed.delete needs key")

  # shortcut: the derived id, not the merge-canonical one; resolve merges once identity resolution (#27) lands
  defp computed_user(_call, nil), do: {:ok, nil}

  defp computed_user(call, %{"app_id" => app_id}) when is_binary(app_id) and app_id != "",
    do: {:ok, Ket.ID.derive_user(call.env_id, :app_user, app_id)}

  defp computed_user(_call, user), do: user_id(user)

  # users.in_cohort (03 §5.4 #25): `{user, cohort}` -> `{member}`, `cohort` a coh_ id or the cohort's name
  def users_in_cohort(call, %{"user" => user, "cohort" => cohort})
      when is_binary(cohort) and cohort != "" do
    with {:ok, id} <- computed_user(call, user),
         {:ok, member} <- Ket.Cohorts.member?(call.env_id, call.project_id, cohort, id),
         do: {:ok, %{member: member}}
  end

  def users_in_cohort(_call, _args), do: invalid("users.in_cohort needs user and cohort")

  # flags.evaluate (#15): `{key, user?}` -> `{value, variant, reason, ...}` with secret-key semantics (05 §6.2): the
  # invocation runs server side, so server-locality flags and per-user overrides apply; no exposure is recorded.
  # flags.evaluate:<key> hooks run (05 §4.4 step 9), except from inside one: a hook reading flags must not recurse
  def flags_evaluate(call, %{"key" => key} = args) when is_binary(key) do
    hook =
      if not String.starts_with?(call[:hook] || "", "flags.evaluate"),
        do: FlagHook.fun(call.env_id)

    with {:ok, user} <- flag_user(call, args["user"]),
         {:ok, _version, results} <-
           Snapshot.evaluate_all(call.env_id, %{"user" => user},
             keys: [key],
             trusted: true,
             hook: hook
           ) do
      case results do
        %{^key => r} -> {:ok, Result.json(r)}
        _ -> {:error, Error.new(:not_found, "no flag #{key} in this environment")}
      end
    end
  end

  def flags_evaluate(_call, _args), do: invalid("flags.evaluate needs key")

  # the ctx user of the invocation is known by its app id; any other usr_ id is evaluated by id only
  defp flag_user(_call, nil), do: {:ok, %{}}

  defp flag_user(_call, %{"app_id" => app}) when is_binary(app) and app != "",
    do: {:ok, %{"appId" => app, "verified" => true}}

  defp flag_user(call, user) do
    with {:ok, id} <- user_id(user) do
      app = call[:app_user]

      if is_binary(app) and Ket.ID.derive_user(call.env_id, :app_user, app) == id,
        do: {:ok, %{"appId" => app, "id" => id, "verified" => true}},
        else: {:ok, %{"id" => id}}
    end
  end

  # flags.override (#16, #66): `{key, user, variant | null, ttl_ms?}`, the only script writer of the reserved
  # `$flags.` namespace: runs `flags.set_user_override` / `flags.clear_user_override` as the script actor, so it
  # has the Ops' validation, source (`script:scv_...`) and audit row (05 §10.2 parity, OD-53)
  def flags_override(call, %{"key" => key, "user" => user} = args) when is_binary(key) do
    with {:ok, id} <- computed_user(call, user) do
      params =
        Map.reject(
          %{
            "key" => key,
            "user_id" => id,
            "variant" => args["variant"],
            "ttl_ms" => args["ttl_ms"]
          },
          &is_nil(elem(&1, 1))
        )

      op =
        if is_nil(args["variant"]),
          do: "flags.clear_user_override",
          else: "flags.set_user_override"

      with {:ok, out} <- Dispatch.run_op(op, call, params, timeout: remaining(call)) do
        log_warning(call, out[:warning])
        {:ok, out}
      end
    end
  end

  def flags_override(_call, _args), do: invalid("flags.override needs key and user")

  # an override is stored either way; the invocation log says when evaluation will ignore it
  defp log_warning(_call, nil), do: :ok

  defp log_warning(call, w),
    do: late(call, [%{"ts" => System.os_time(:millisecond), "lvl" => "warn", "msg" => w}], [], [])

  # ctx.user.offers (05 §10.3, §11.7): the offers.list_active / offers.grant / offers.revoke Ops, so a script's grant
  # is validated and audited as the API's (as the script actor, source `script:<id>`)
  def offers_active(call, %{"user" => user}) do
    with {:ok, id} <- computed_user(call, user),
         {:ok, out} <-
           Dispatch.run_op("offers.list_active", call, %{"user_id" => id},
             timeout: remaining(call)
           ) do
      {:ok,
       for g <- out.offers do
         %{
           key: g.key,
           value: g.value,
           grantedAt: g.granted_at,
           expiresAt: g.expires_at,
           source: g.source
         }
       end}
    end
  end

  def offers_active(_call, _args), do: invalid("offers.active needs user")

  def offers_grant(call, %{"key" => key, "user" => user} = args) when is_binary(key) do
    with {:ok, id} <- computed_user(call, user) do
      params =
        Map.reject(
          %{
            "key" => key,
            "user_id" => id,
            "value" => args["value"],
            "ttl_ms" => args["ttl_ms"],
            "replace" => args["replace"],
            "idem" => args["idem"]
          },
          &is_nil(elem(&1, 1))
        )

      with {:ok, out} <- Dispatch.run_op("offers.grant", call, params, timeout: remaining(call)),
           do: {:ok, %{status: out.status}}
    end
  end

  def offers_grant(_call, _args), do: invalid("offers.grant needs key, user and value")

  def offers_revoke(call, %{"key" => key, "user" => user}) when is_binary(key) do
    with {:ok, id} <- computed_user(call, user),
         {:ok, out} <-
           Dispatch.run_op("offers.revoke", call, %{"key" => key, "user_id" => id},
             timeout: remaining(call)
           ),
         do: {:ok, %{revoked: out.revoked}}
  end

  def offers_revoke(_call, _args), do: invalid("offers.revoke needs key and user")

  # flags.get_override [added]: `{key, user}` -> `{override: {variant, expiresAt} | null}`, so ctx.user.flags.get
  # needs flags:read like the rest of UserFlags (a plain user.kv.get of "$flags." would need kv:read)
  def flags_get_override(call, %{"key" => key, "user" => user}) when is_binary(key) do
    with {:ok, id} <- computed_user(call, user),
         {:ok, entry} <- Ket.UserKV.get(call.env_id, id, "$flags." <> key) do
      {:ok, %{override: entry && entry.value}}
    end
  end

  def flags_get_override(_call, _args), do: invalid("flags.get_override needs key and user")

  def log_flush(call, %{"lines" => lines}) when is_list(lines) do
    lines = Enum.take(lines, @max_lines)

    # a scratch run's lines go to its live console only (03 §22)
    for line <- lines, is_map(line), is_nil(call[:scratch]) do
      level = Map.get(@levels, line["lvl"], :info)
      # 03 §11: secret values this invocation received never reach the log
      # the exact-value scrub first: a cut or redacted copy of a secret would no longer match
      msg =
        Secrets.scrub(call.inv, to_string(line["msg"]))
        |> Observe.Redact.scrub()
        |> String.slice(0, @max_line)

      Logger.log(level, "script #{call.inv}: " <> msg)
    end

    late(call, lines, [], [])
    {:ok, %{}}
  end

  def log_flush(_call, _args), do: invalid("log.flush needs lines")

  @doc false
  # host-only: logs/errors/bridge stats of an invocation whose sync hook returned with floating calls
  def invocation_complete(call, args) do
    logs = list(args["logs"])
    errors = list(args["errors"])
    bridge = if is_map(args["bridge"]), do: args["bridge"], else: %{}

    for line <- Enum.take(logs, @max_lines), is_map(line) do
      level = Map.get(@levels, line["lvl"], :info)

      # the exact-value scrub first: a cut or redacted copy of a secret would no longer match
      msg =
        Secrets.scrub(call.inv, to_string(line["msg"]))
        |> Observe.Redact.scrub()
        |> String.slice(0, @max_line)

      Logger.log(level, "script #{call.inv}: " <> msg)
    end

    late(call, logs, errors, list(args["spans"]))

    for e <- Enum.take(errors, 20), is_map(e) do
      Logger.error(
        Secrets.scrub(
          call.inv,
          "script #{call.inv} late error: #{String.slice(to_string(e["name"]), 0, 100)}: " <>
            (e["message"] |> to_string() |> Observe.Redact.scrub() |> String.slice(0, @max_line))
        )
      )
    end

    :telemetry.execute(
      [:ket, :scripts, :invocation, :complete],
      %{
        calls: int(bridge["calls"]),
        us: int(bridge["us"]),
        logs: length(logs),
        errors: length(errors)
      },
      %{inv: call.inv, env_id: call.env_id}
    )

    {:ok, %{}}
  end

  # script_logs (03 §14.1); a scratch run (03 §22) and a scripts.test invocation report to their caller instead
  defp late(%{scratch: %{sink: sink}} = call, logs, errors, _spans) do
    send(
      sink,
      {:ket_scratch, call.inv,
       {:logs, Secrets.scrub(call.inv, logs), Secrets.scrub(call.inv, errors)}}
    )

    :ok
  end

  defp late(%{test: %{sink: sink}} = call, logs, errors, spans) do
    send(
      sink,
      {:ket_late, call.inv,
       %{
         logs: Secrets.scrub(call.inv, logs),
         errors: Secrets.scrub(call.inv, errors),
         spans: spans
       }}
    )

    :ok
  end

  # 03 §11: persisted script_logs never carry a secret value this invocation received
  defp late(call, logs, errors, spans),
    do: Observe.late(call, Secrets.scrub(call.inv, logs), Secrets.scrub(call.inv, errors), spans)

  defp list(l) when is_list(l), do: l
  defp list(_), do: []
  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(_), do: 0

  # bound to op and key, so reusing an idem for another key is a new write, not a replay; fixed size in shard state
  defp idem_key(op, key, idem),
    do: Base.url_encode64(:crypto.hash(:sha256, [op, 0, key, 0, idem]), padding: false)

  defp remaining(call), do: max(call.deadline_mono_ms - System.monotonic_time(:millisecond), 1)
  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
  defp unavailable(msg), do: {:error, Error.new(:unavailable, "not available yet: " <> msg)}
end
