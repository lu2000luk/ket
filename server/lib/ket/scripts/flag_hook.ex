defmodule Ket.Scripts.FlagHook do
  @moduledoc """
  Step 9 of flag evaluation (05 §4.4, 03 §6.2 `flags.evaluate:<key>`): `fun/2` builds the `:hook` function
  `Ket.Flags.Snapshot.evaluate_all/3` hands to `Ket.Flags.Eval`, which calls it for each flag with
  `hook_enabled` whose result the rules served (`Ket.Flags.Eval.hookable?/1`).

  Sync (`flags.flag(k).evaluate = fn`, fan-out `pick`): the first handler returning anything but `undefined` decides
  (Dispatch stops there, so an unknown variant from it keeps the rules' result rather than falling through); a variant
  key (or `{"variant": key}`) is served; a variant of the flag other than the served one is served with reason
  `TARGETING_MATCH` / `HOOK` (`Ket.Flags.Eval.hooked/3`). Fail-open: no handler, `undefined`, an unknown variant, a
  timeout, an error, an open breaker or a spent budget keep the rules' result. Budget: each handler gets the family
  default (20 ms, `hook({timeoutMs})` up to 50 ms), and all hooks of one evaluation request share
  50 ms (`:budget_ms`): once it is spent the remaining hooked flags keep their rules' result, so one request never
  waits on hooks longer than that (the clock starts at the request's first hook).

  Cache (03 §6.2): a decision (a variant or "keep") is kept 60 s per node, keyed by (env, flag,
  `fv`, the env's handler registry version, bucketing unit, the rules' variant), so a flag edit or a script deploy
  invalidates it; failures are never kept. No unit, no cache.

  `.background` (`flags.flag(k).evaluate.background = fn`): fired with the final result (after the sync hook and the
  cache) on every evaluation that ran step 9; its return value is ignored.

  ctx (03 §7 `FlagContext`): `flag` (`key`, `variants: [{key, value}]`), `result` (the rules' result, or the final
  one for `.background`, in the `/f/v1/evaluate` wire form), `props` (the user's props, request over profile),
  `client` (`:client` opt, nil when unknown), `user` (the 03 §7 `HookUser` built from the evaluation context, which
  the snapshot already filled: no extra reads) and `context` (the rest of the evaluation context: `device`, `app`,
  `ctx`, `geo`, `request`).

  Opts: `:budget_ms`, `:peek` (`flags.explain`: no cache read or write, no `.background`), `:client`, `:request_id`.

  Telemetry `[:ket, :flags, :hook]` with `%{duration: native}` and `%{env_id, key, outcome}` per step 9: `hook`
  (a variant was served), `keep` (handlers kept the result), `cached`, `failed` (fail-open), `budget`.
  """
  import Cachex.Spec, only: [hook: 1]

  alias Ket.Flags.Eval
  alias Ket.Flags.Eval.Result
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.Registry

  @cache :ket_flag_hooks
  @ttl_ms 60_000
  @budget_ms 50
  # Dispatch refuses under 2 ms plus the hook's p50 anyway (03 §6.2 rule 6); skipping here keeps the breaker clean
  @min_ms 2
  @max_entries 100_000

  @doc false
  def child_spec(_),
    do:
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_entries, [], []})]]]},
        id: @cache
      )

  @doc "The `:hook` function of one evaluation request in `env_id` (see the moduledoc for `opts`)."
  @spec fun(String.t(), keyword()) :: (map(), Result.t(), map() -> Result.t())
  def fun(env_id, opts \\ []) do
    # the budget starts at the first hook, not at the snapshot read or context fill before it
    deadline = {:atomics.new(1, signed: true), Keyword.get(opts, :budget_ms, @budget_ms)}
    fn f, r, ctx -> run(env_id, f, r, ctx, deadline, opts) end
  end

  @doc "Drops every kept decision (tests)."
  def clear do
    {:ok, _} = Cachex.clear(@cache)
    :ok
  end

  defp run(env_id, f, r, ctx, deadline, opts) do
    case Registry.entry(env_id) do
      {version, %{hooks: hooks}} ->
        sync = "flags.evaluate:" <> f.key
        bg = "flags.evaluate.background:" <> f.key
        t0 = System.monotonic_time()

        {final, outcome} =
          if is_map_key(hooks, sync),
            do:
              decide(
                env_id,
                sync,
                f,
                r,
                ctx,
                deadline,
                cache_key(env_id, version, f, r, opts),
                opts
              ),
            else: {r, :keep}

        if is_map_key(hooks, sync),
          do:
            :telemetry.execute(
              [:ket, :flags, :hook],
              %{duration: System.monotonic_time() - t0},
              %{env_id: env_id, key: f.key, outcome: outcome}
            )

        if is_map_key(hooks, bg) and opts[:peek] != true,
          do: background(env_id, bg, f, final, ctx, opts)

        final

      nil ->
        r
    end
  end

  defp decide(env_id, hook_id, f, r, ctx, deadline, key, opts) do
    case cached(key) do
      {:ok, v} ->
        {Eval.hooked(f, r, v), :cached}

      :miss ->
        remaining = deadline_ms(deadline) - now()

        if remaining < @min_ms,
          do: {r, :budget},
          else: invoke(env_id, hook_id, f, r, ctx, remaining, key, opts)
    end
  end

  defp invoke(env_id, hook_id, f, r, ctx, remaining, key, opts) do
    out =
      Dispatch.run(env_id, hook_id, fn -> ctx(f, r, ctx, opts) end,
        trigger_id: "flg:" <> Ecto.UUID.generate(),
        user: app_user(ctx),
        deadline_ms: remaining,
        request_id: opts[:request_id]
      )

    case out do
      {:ok, %{results: [res | _]}} ->
        v = variant(res)
        put(key, v)
        hooked = Eval.hooked(f, r, v)
        {hooked, if(hooked.reason_detail == "HOOK", do: :hook, else: :keep)}

      {:ok, %{results: [], failures: []}} ->
        put(key, nil)
        {r, :keep}

      # the handlers went away since the registry read
      :none ->
        {r, :keep}

      # fail-open (the family's fail mode is `open`; a failed handler only lands in `failures`)
      _ ->
        {r, :failed}
    end
  end

  defp background(env_id, hook_id, f, final, ctx, opts) do
    _ =
      Dispatch.run(env_id, hook_id, fn -> ctx(f, final, ctx, opts) end,
        trigger_id: "flg:" <> Ecto.UUID.generate(),
        user: app_user(ctx),
        request_id: opts[:request_id]
      )

    :ok
  end

  defp variant(v) when is_binary(v), do: v
  defp variant(%{"variant" => v}) when is_binary(v), do: v
  defp variant(_), do: nil

  # --- cache ---

  defp cache_key(_env_id, _version, _f, %Result{unit: nil}, _opts), do: nil

  # an attribute unit (e.g. an org id) is caller-supplied: one caller's decision must not be served to the unit's others
  defp cache_key(_env_id, _version, %{bucket_by: {:attr, _}}, _r, _opts), do: nil

  defp cache_key(env_id, version, f, r, opts) do
    if opts[:peek] == true, do: nil, else: {env_id, f.key, f.fv, version, r.unit, r.variant}
  end

  defp cached(nil), do: :miss

  defp cached(key) do
    case Cachex.get(@cache, key) do
      {:ok, {:v, v}} -> {:ok, v}
      _ -> :miss
    end
  end

  defp put(nil, _v), do: :ok

  defp put(key, v) do
    _ = Cachex.put(@cache, key, {:v, v}, expire: @ttl_ms)
    :ok
  end

  # --- ctx (03 §7 FlagContext) ---

  defp ctx(f, r, ctx, opts) do
    user = if is_map(ctx["user"]), do: ctx["user"], else: %{}

    %{
      flag: %{
        key: f.key,
        variants: f.variants |> Enum.sort() |> Enum.map(fn {k, v} -> %{key: k, value: v} end)
      },
      result: Result.json(r),
      props: map(user["props"]),
      client: opts[:client],
      user: hook_user(user, ctx["$proven"] == true),
      context: Map.drop(ctx, ["user", "$proven"])
    }
  end

  @doc """
  The 03 §7 `HookUser` of an evaluation context's filled `user` (`Ket.Flags.Snapshot.context/3`); `verified`: a Ket
  user token or a server key proved it (not the require_verified_identity opt-out). Shared with `ui.props`.
  """
  @spec hook_user(map(), boolean()) :: map()
  def hook_user(u, verified) do
    kv = map(u["kv"])
    now = System.os_time(:millisecond)

    %{
      id: u["id"],
      appId: u["appId"],
      anonymousId: u["anonymousId"],
      verified: verified,
      props: map(u["props"]),
      propsLoaded: Map.has_key?(u, "counts"),
      counts: map(u["counts"]),
      devices: [],
      os: [],
      lastSeenAt: u["lastSeen"],
      flags:
        for(
          {"$flags." <> k, %{"variant" => v} = o} <- kv,
          is_binary(v),
          not is_integer(o["expiresAt"]) or o["expiresAt"] > now,
          into: %{},
          do: {k, v}
        )
    }
  end

  defp app_user(%{"user" => %{"appId" => app}}) when is_binary(app) and app != "", do: app
  defp app_user(_), do: nil

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp now, do: System.monotonic_time(:millisecond)

  # 0: not started (monotonic time can be negative, so the start is stored as a deadline + 1 offset)
  defp deadline_ms({ref, budget}) do
    case :atomics.get(ref, 1) do
      0 ->
        d = now() + budget
        :atomics.put(ref, 1, d + 1)
        d

      stored ->
        stored - 1
    end
  end
end
