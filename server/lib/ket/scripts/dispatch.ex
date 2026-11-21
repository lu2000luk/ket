defmodule Ket.Scripts.Dispatch do
  @moduledoc """
  Hook dispatch (03 §6.3). `run/4` reads the env's compiled handler registry from ETS (no process hop), builds the
  ctx only when the hook has handlers, then per handler: canary or stable (03 §9.5), prefilter, sampling and the
  circuit breaker (03 §6.2 rules 2, 3, 5), then the variant:

    * sync, request-path family: runs in the caller's process and returns the outcome;
    * sync, post-ack: returns a `Task` (`Task.async/1`, owned by the call site) that the call site awaits before
      its next step; a GenServer call site can take the task's `{ref, outcome}` message instead of blocking;
    * `.background`: never awaited, at-most-once, on a `Task.Supervisor` bounded at `2 × procs × max_inflight`;
    * durable (`durable: true` handlers, always-durable families): `{:error, %Ket.Error{code: :durable_unavailable}}`
      until roadmap #51 adds the WAL consumer and Oban path (03 §10). An always-durable family whose job already
      exists (`webhooks.receive`) calls `run_job/4` from inside that job instead.

  Sync outcome: `{:ok, %{results: [result], effects: [effect]}}`, results (non-null ones) and effects in handler
  order. Multiple handlers run by the catalog's `fanout` (03 §6.2 rule 1): `:pick` / `:single` stop at the first
  defined result, `:chain` runs them one after the other (opt `:chain` builds the next handler's ctx from the
  previous one's result), `:all` concurrently. One shared deadline: the largest handler timeout (family default, or
  the decide default for `decide: true` handlers, unless the handler sets `timeout_ms`), bounded by the family max
  and the caller's `:deadline_ms`. A failed handler (error, timeout, killed, effect_rejected, circuit_open, shed,
  rejected) contributes nothing, so `open` and `log` hooks see the defaults; under fail mode `:closed` (the
  family's, or a handler's `fail_mode: :closed` where the family has `allow_fail_closed?`) the run is
  `{:error, %Ket.Error{code: :hook_failed, details: %{status, script}}}`.

  Load shedding (03 §6.3) on the `:default` pool: `.background` keeps a quarter of the pool's in-flight slots free
  and is `shed` past that or when its supervisor is full; post-ack sync keeps an eighth free (`shed`); request-path
  sync goes to the router and is `rejected` when every candidate is full.

  Handler (compiled by the deploy, #52; installed with `install/2`):

      %{script: "slug", script_id: "scr_…", priority: 0,
        stable: target, canary: target | nil, canary_bp: 0..10_000,
        prefilter: (ctx -> boolean) | nil,       # compiled KEX `when` (03 §6.2 rule 2)
        sample: 0.0..1.0 | nil, timeout_ms: pos_integer | nil, decide: boolean,   # ai: ["decide"]
        fail_mode: :closed | nil, durable: boolean,
        ttl_ms: pos_integer | nil,                # computed.compute: `computed.value(k, {ttlMs})`
        auth: :sk | :pk | :pk_verified | nil}     # http.route: who may call it (02 Â§11.2, default :sk)
      target = %{deployment_id, version_key, scv_id, capabilities: [cap], on_behalf_of: member_id | nil}
  """
  use Supervisor

  alias Ket.Error
  alias Ket.Flags.Hash
  alias Ket.Scripts.Dispatch.{Breaker, Effects, Observe, Registry}
  alias Ket.Scripts.{HookCatalog, Runtime}

  @background Ket.Scripts.Dispatch.Background
  # 03 §6.2 rule 6. shortcut: p50(hook) is not tracked yet (#57), so the floor is the fixed 2 ms
  @min_budget_ms 2

  @doc "Starts the registry tables and the bounded `.background` supervisor; `boot` is the `Ket.Config` list."
  def start_link(boot), do: Supervisor.start_link(__MODULE__, boot, name: __MODULE__)

  @impl true
  def init(boot) do
    # owned by this supervisor: they live as long as dispatch does
    Registry.create()
    Breaker.create()
    bound = 2 * Keyword.fetch!(boot, :workerd_procs) * Keyword.fetch!(boot, :scripts_max_inflight)

    Supervisor.init([{Task.Supervisor, name: @background, max_children: bound}],
      strategy: :one_for_one
    )
  end

  @doc """
  Installs (or atomically replaces) the handler registry of `env_id`:
  `%{version, project_id, org_id, hooks: %{hook_id => [handler]}}`, sync and `.background` ids side by side.
  Every hook id must parse (`Ket.Scripts.HookCatalog.parse_id/1`), else nothing is installed.
  """
  @spec install(String.t(), map()) :: :ok | {:error, Error.t()}
  defdelegate install(env_id, registry), to: Registry

  @doc "Whether `env_id` has an `events.trigger` handler (either variant) for event `name`. O(1), for ingest."
  @spec subscribed?(String.t(), String.t()) :: boolean()
  defdelegate subscribed?(env_id, name), to: Registry

  @doc "The handlers of `hook_id` in `env_id` (priority order), `[]` when none."
  @spec handlers(String.t(), String.t()) :: [map()]
  defdelegate handlers(env_id, hook_id), to: Registry

  @doc "`[{hook_id, handler}]` of the sync `http.route:<METHOD> <path>` hooks the script `script` (slug) handles."
  @spec routes(String.t(), String.t()) :: [{String.t(), map()}]
  defdelegate routes(env_id, script), to: Registry

  @doc """
  Dispatches `hook_id` in `env_id`. `ctx_fun` (0-arity, returns the JSON ctx) is called only when there are
  handlers. `:none` when there are none; otherwise see the moduledoc for each variant's return.

  Opts: `:trigger_id` (required: what fired the hook, e.g. the event uuid; seeds the idempotency key, sampling and
  the canary bucket of anonymous calls), `:user` (user or anonymous id: sticky canary), `:deadline_ms` (the caller's
  remaining budget), `:request_id`, `:script` (run only that script's handlers: `/c/v1/fn/<script>`), `:chain` (`(ctx, result, effects -> ctx)`, effect hooks) and `:on_effects`
  (`([effect] -> any)`: applies a `.background` handler's validated effects through the owning context).
  """
  @spec run(String.t(), String.t(), (-> map()), keyword()) ::
          :none | :ok | {:ok, map()} | {:error, Error.t()} | Task.t()
  def run(env_id, hook_id, ctx_fun, opts) do
    case Registry.lookup(env_id, hook_id) do
      nil ->
        :none

      {family_id, variant, handlers, env} ->
        case only(handlers, opts[:script]) do
          [] -> :none
          hs -> dispatch(env_id, hook_id, {family_id, variant, hs, env}, ctx_fun, opts)
        end
    end
  end

  defp only(handlers, nil), do: handlers
  defp only(handlers, script), do: Enum.filter(handlers, &(&1.script == script))

  # step 1b, branch routing (03 §21.7, a later issue), replaces `handlers` here
  defp dispatch(env_id, hook_id, {family_id, variant, handlers, env}, ctx_fun, opts) do
    {:ok, family} = HookCatalog.family(family_id)

    s = %{
      env_id: env_id,
      env: env,
      hook: hook_id,
      family: family,
      variant: variant,
      trigger: Keyword.fetch!(opts, :trigger_id),
      user: opts[:user],
      opts: opts
    }

    cond do
      family.always_durable? -> durable()
      variant == :background -> background(handlers, ctx_fun, s)
      family.request_path? -> sync(handlers, ctx_fun, s)
      true -> Task.async(fn -> sync(handlers, ctx_fun, s) end)
    end
  end

  @doc """
  Runs always-durable hook `hook_id` (the plain id) from inside the Oban job that carries it: the plain path of an
  always-durable family is durable because it already runs in a job (03 §6.2), so the job's retries, backoff and
  dead letter are the durability (03 §10.2). Roadmap #51's `Ket.Scripts.Jobs.Invoke` can call the same path.

  Handlers of the plain id and of its `.background` alias run concurrently (independent invocations, rule 1), each
  with its own deadline (`timeout_ms` or the family default, bounded by the family max) and the bridge's durable
  limits. `:trigger_id` must be stable across the job's retries (the job or message id): the idempotency key, and
  with it every bridge write, dedupes on it. `:none` without handlers, `{:ok, %{results, effects}}` when none
  failed, otherwise `{:error, %Ket.Error{code: :hook_failed}}` (the job fails and Oban retries), and
  `{:error, %Ket.Error{code: :unavailable}}` on a node without the dispatcher.
  """
  @spec run_job(String.t(), String.t(), (-> map()), keyword()) ::
          :none | {:ok, map()} | {:error, Error.t()}
  def run_job(env_id, hook_id, ctx_fun, opts) do
    {:ok, %{family: family_id, variant: :sync, key: key}} = HookCatalog.parse_id(hook_id)
    {:ok, %{always_durable?: true} = family} = HookCatalog.family(family_id)
    alias_id = family_id <> ".background" <> if(key, do: ":" <> key, else: "")

    entries =
      for id <- [hook_id, alias_id],
          entry <- List.wrap(Registry.lookup(env_id, id)),
          do: {id, entry}

    cond do
      # shortcut: the job runs on its own node; until #51 forwards to a `scripts` node, jobs and scripts share one
      not Registry.running?() ->
        {:error, Error.new(:unavailable, "this node does not run scripts")}

      entries == [] ->
        :none

      true ->
        durable_job(env_id, family, entries, ctx_fun, opts)
    end
  end

  defp durable_job(env_id, family, entries, ctx_fun, opts) do
    v = HookCatalog.variant(family, :sync)
    ctx = ctx_fun.()

    entries
    |> Enum.flat_map(fn {id, {_family_id, variant, handlers, env}} ->
      s = %{
        env_id: env_id,
        env: env,
        hook: id,
        family: family,
        variant: variant,
        trigger: Keyword.fetch!(opts, :trigger_id),
        user: opts[:user],
        opts: opts,
        class: :durable,
        allowed: v.effects_allowed,
        sink: :return
      }

      for h <- handlers, do: {h, Map.put(s, :timeout, sync_timeout(h, v))}
    end)
    |> Enum.map(fn {h, s} ->
      Task.async(fn -> {h, call(h, ctx, Map.put(s, :deadline, now_ms() + s.timeout))} end)
    end)
    # bounded: every invocation gives up at its deadline plus the Runtime's Finch slack
    |> Task.await_many(:infinity)
    |> fold(%{v | fail_mode: :closed})
  end

  # durable execution (03 §10: WAL consumer + Oban) is roadmap #51; it replaces this
  defp durable,
    do: {:error, Error.new(:durable_unavailable, "durable hooks are not available yet")}

  # --- sync --------------------------------------------------------------------------------------------------

  defp sync(handlers, ctx_fun, s) do
    v = HookCatalog.variant(s.family, :sync)

    timeout =
      handlers
      |> Enum.map(&sync_timeout(&1, v))
      |> Enum.max()
      |> min(s.opts[:deadline_ms] || v.max_timeout_ms)

    s =
      Map.merge(s, %{
        class: if(s.family.request_path?, do: :request, else: :post_ack),
        allowed: v.effects_allowed,
        sink: :return,
        deadline: now_ms() + timeout
      })

    ctx = ctx_fun.()

    outs =
      case v.fanout do
        f when f in [:pick, :single] -> pick(handlers, ctx, s)
        :chain -> sequential(handlers, ctx, s)
        :all -> concurrent(handlers, ctx, s)
      end

    fold(outs, v)
  end

  # scripts declaring `ai: ["decide"]` get the longer AI deadlines (03 §6.2)
  defp sync_timeout(h, %{decide_default_timeout_ms: dd} = v) when dd != nil and h.decide == true,
    do: min(h[:timeout_ms] || dd, v.decide_max_timeout_ms)

  defp sync_timeout(h, v), do: min(h[:timeout_ms] || v.default_timeout_ms, v.max_timeout_ms)

  defp pick([], _ctx, _s), do: []

  defp pick([h | rest], ctx, s) do
    case call(h, ctx, s) do
      {:ok, r, _} = out when r != nil -> [{h, out}]
      out -> [{h, out} | pick(rest, ctx, s)]
    end
  end

  defp sequential(handlers, ctx, s) do
    chain = s.opts[:chain] || fn ctx, _result, _effects -> ctx end

    handlers
    |> Enum.map_reduce(ctx, fn h, ctx ->
      case call(h, ctx, s) do
        {:ok, r, e} = out -> {{h, out}, chain.(ctx, r, e)}
        out -> {{h, out}, ctx}
      end
    end)
    |> elem(0)
  end

  # :infinity is bounded: Runtime.invoke gives up at the deadline plus its Finch slack
  defp concurrent(handlers, ctx, s) do
    handlers
    |> Enum.map(fn h -> Task.async(fn -> {h, call(h, ctx, s)} end) end)
    |> Task.await_many(:infinity)
  end

  defp fold(outs, v) do
    Enum.reduce_while(outs, {:ok, %{results: [], effects: []}}, fn
      {_, {:ok, r, e}}, {:ok, acc} ->
        results = if r == nil, do: acc.results, else: acc.results ++ [r]
        {:cont, {:ok, %{results: results, effects: acc.effects ++ e}}}

      {h, {:error, status}}, acc ->
        # `hook({onError: "closed"})` only where the family allows it
        if v.fail_mode == :closed or (h[:fail_mode] == :closed and v.allow_fail_closed?),
          do: {:halt, {:error, failed(h, status)}},
          else: {:cont, acc}

      {_, :filtered}, acc ->
        {:cont, acc}
    end)
  end

  defp failed(h, status),
    do:
      Error.new(:hook_failed, "hook handler failed: #{status}", %{
        status: status,
        script: h.script
      })

  defp call(h, ctx, s) do
    case admit(h, ctx, s) do
      {:ok, t} -> invoke(h, t, ctx, s)
      {:skip, status, t} -> skip(h, t, s, status)
    end
  end

  # --- .background -------------------------------------------------------------------------------------------

  defp background(handlers, ctx_fun, s) do
    v = HookCatalog.variant(s.family, :background)
    ctx = ctx_fun.()

    s =
      Map.merge(s, %{
        class: :background,
        allowed: v.effects_allowed,
        sink: s.opts[:on_effects] || fn _ -> :ok end
      })

    Enum.reduce(handlers, :ok, fn h, acc ->
      if h[:durable] do
        durable()
      else
        launch(h, ctx, s, min(h[:timeout_ms] || v.default_timeout_ms, v.max_timeout_ms))
        acc
      end
    end)
  end

  defp launch(h, ctx, s, timeout) do
    case admit(h, ctx, s) do
      {:skip, status, t} ->
        skip(h, t, s, status)

      {:ok, t} ->
        started =
          headroom?(:background) and
            match?(
              {:ok, _},
              Task.Supervisor.start_child(@background, fn ->
                invoke(h, t, ctx, Map.put(s, :deadline, now_ms() + timeout))
              end)
            )

        unless started, do: skip(h, t, s, :shed)
    end
  end

  # --- one handler -------------------------------------------------------------------------------------------

  # steps 2 and 3: canary pick, prefilter, sampling, breaker
  defp admit(h, ctx, s) do
    t = target(h, s)

    cond do
      not passes?(h, ctx, s) -> {:skip, :filtered, t}
      not Breaker.allow?({t.deployment_id, s.hook}) -> {:skip, :circuit_open, t}
      true -> {:ok, t}
    end
  end

  # 03 §9.5: murmur3(env ‖ script ‖ unit) mod 10000 < rollout_bp, sticky per user
  defp target(%{canary: %{} = canary} = h, s) do
    if rem(Hash.murmur3(s.env_id <> h.script_id <> (s.user || s.trigger)), 10_000) < h.canary_bp,
      do: canary,
      else: h.stable
  end

  defp target(h, _s), do: h.stable

  defp passes?(h, ctx, s) do
    (h[:prefilter] == nil or h.prefilter.(ctx) == true) and
      (h[:sample] == nil or rem(Hash.murmur3(s.trigger), 10_000) < round(h.sample * 10_000))
  end

  defp skip(h, t, s, status) do
    record(h, t, s, status, 0)
    if status == :filtered, do: :filtered, else: {:error, status}
  end

  defp invoke(h, t, ctx, s) do
    t0 = System.monotonic_time(:microsecond)
    remaining = s.deadline - now_ms()

    out =
      cond do
        remaining < @min_budget_ms -> {:error, :rejected}
        s.class == :post_ack and not headroom?(:post_ack) -> {:error, :shed}
        true -> t |> request(ctx, s, remaining) |> outcome(s)
      end

    status =
      case out do
        {:ok, _, _} -> :ok
        {:error, st} -> st
      end

    Breaker.record({t.deployment_id, s.hook}, status)
    record(h, t, s, status, System.monotonic_time(:microsecond) - t0)
    out
  end

  defp request(t, ctx, s, remaining) do
    bridge =
      t
      |> Map.take([:scv_id, :capabilities, :on_behalf_of])
      |> Map.merge(%{
        env_id: s.env_id,
        project_id: s.env.project_id,
        org_id: s.env.org_id,
        variant: if(s.class == :durable, do: :durable, else: s.variant),
        request_path: s.class == :request
      })

    Runtime.invoke(t.version_key, s.hook, %{v: 1, env: s.env_id, ctx: ctx},
      deadline_ms: remaining,
      request_id: s.opts[:request_id],
      bridge_ctx: bridge,
      # stable across retries: the shim derives ctx.invocation.idempotencyKey from these (03 §16)
      trigger_id: s.trigger,
      deployment_id: t.deployment_id
    )
  end

  # 03 §4.1: effects of a handler that threw are discarded
  defp outcome({:ok, %{"error" => _}}, _s), do: {:error, :error}

  defp outcome({:ok, resp}, s) do
    with {:ok, effects} <- Effects.apply(s.allowed, resp["effects"] || [], s.sink),
         do: {:ok, resp["result"], effects}
  end

  defp outcome({:error, %Error{code: code}}, s), do: {:error, status(code, s.class)}

  defp status(:script_timeout, _), do: :timeout
  defp status(:script_killed, _), do: :killed

  defp status(code, class) when code in [:script_rejected, :script_unavailable],
    do: if(class == :request, do: :rejected, else: :shed)

  defp status(_code, _class), do: :error

  # .background keeps a quarter of the pool free for sync hooks, post-ack sync an eighth for request-path ones
  # (shortcut: fixed reserves; tune them once queue depth is measured, #57)
  defp headroom?(class) do
    {free, cap} = Runtime.headroom(:default)
    free > div(cap, if(class == :background, do: 4, else: 8))
  end

  defp record(h, t, s, status, us) do
    Observe.record(%{
      env_id: s.env_id,
      hook: s.hook,
      variant: s.variant,
      status: status,
      script: h.script,
      deployment_id: t.deployment_id,
      trigger_id: s.trigger,
      duration_us: us
    })
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
