defmodule Ket.Scripts.Dispatch do
  @moduledoc """
  Hook dispatch (03 §6.3). `run/4` reads the env's compiled handler registry from ETS (no process hop), builds the
  ctx only when the hook has handlers, then per handler: canary or stable (03 §9.5), prefilter, sampling and the
  circuit breaker (03 §6.2 rules 2, 3, 5), then the variant:

    * sync, request-path family: runs in the caller's process and returns the outcome;
    * sync, post-ack: returns a `Task` (`Task.async/1`, owned by the call site) that the call site awaits before
      its next step; a GenServer call site can take the task's `{ref, outcome}` message instead of blocking;
    * `.background`: never awaited, at-most-once, on a `Task.Supervisor` bounded at `2 × procs × max_inflight`;
    * durable (03 §10.1): a `.background` handler with `durable: true` becomes one `Ket.Scripts.Jobs.Invoke` job,
      inserted by `Ket.Scripts.Dispatch.DurableBuffer` (`Oban.insert_all` every 50 ms; `run/4` answers `:ok`), except
      on `events.trigger.background:<name>`: those run from the edge's hook WAL consumer
      (`Ket.Scripts.Dispatch.WalConsumer`), so the call site skips them. An always-durable family's `run/4` is
      `enqueue/4`: one `Invoke` job per handler of the plain id and its `.background` alias, inserted before it
      returns. A family whose job already exists (`webhooks.receive`) calls `run_job/4` from inside that job instead.
      `durable_jobs/4` builds the jobs' args and `run_durable/2` runs one (the job's `perform/1`, the WAL consumer).

  Sync outcome: `{:ok, %{results: [result], effects: [effect], failures: [%{script, status}]}}`, results (non-null
  ones), effects and the failed handlers that the fail mode let pass, in handler order. Multiple handlers run by the catalog's `fanout` (03 §6.2 rule 1): `:pick` / `:single` stop at the first
  defined result, `:chain` runs them one after the other (opt `:chain` builds the next handler's ctx from the
  previous one's result), `:all` concurrently. One shared deadline: the largest handler timeout (family default, or
  the decide default for `decide: true` handlers, unless the handler sets `timeout_ms`), bounded by the family max
  and the caller's `:deadline_ms`. A failed handler (error, timeout, killed, effect_rejected, circuit_open, shed,
  rejected) contributes nothing, so `open` and `log` hooks see the defaults; under fail mode `:closed` (the
  family's, or a handler's `fail_mode: :closed` where the family has `allow_fail_closed?`) the run is
  `{:error, %Ket.Error{code: :hook_failed, details: %{status, script}}}`.

  Cluster (01 §7.1): every node holds every env's registry (`install/2` applies it on all nodes through PubSub, a
  starting node asks its peers for theirs), so edge and API nodes find handlers without a hop. A node that does not
  run the dispatcher (no `scripts` role) forwards the invocation to a `scripts` node (`Ket.Cluster` group
  `:scripts`, picked by the trigger id) with `:erpc`: request-path sync waits for the remote outcome, post-ack sync
  is a local task around that call, `.background` is a cast. No scripts node: the handlers count as `rejected` and
  the fail mode applies. `reload/1` re-reads an env's registry from `config :ket, Ket.Scripts.Dispatch,
  registry_source: mod` (`mod.fetch(env_id) :: {:ok, registry} | :none`; default `Ket.Scripts.Deployments`, #52).

  Loops (03 §6.2 rule 4): opt `:origin` (`origin/2` of a script-emitted event) skips every handler whose
  `script|hook` is already in the event's chain and gives the invocation its depth, which the bridge's
  `events.trigger` checks (at most 3).

  Branch routing (03 §6.3 step 1b, §21.7, `Ket.Scripts.BranchRouting`): when the registry has `routing` for the
  hook, the in-scope branch flags are evaluated once for the invocation's `:user` and each routed script's handler
  is swapped for its branch deployment's (or dropped, when that branch version lacks the hook), before every other
  step; with no branch flag in scope nothing is evaluated. Durable jobs keep the branch deployment they were
  routed to across retries.

  Results (rule 7) are checked against the family's `result_schema` (`Ket.Scripts.Dispatch.Result`); an invalid one
  is the handler's failure, status `invalid_result`. Deadlines (rule 6): no invocation when the remaining budget is
  under 2 ms plus the hook's p50 (`Ket.Scripts.Dispatch.Stats`), status `rejected`. The breaker (rule 5) opens on 5
  consecutive failures or over 50 % failures of at least 20 calls in 10 s.

  Hook output cache (03 §6.4, R-27, `Ket.Scripts.Dispatch.Cache`): a sync handler with `deps` on a cacheable
  family answers from the cache when its key (version key, hook, registration index, env, fingerprint of the
  declared ctx paths) has an entry: no invocation, the cached result, its effects re-applied, an `ok` record with
  `cache: :hit`. A miss invokes and stores a successful result whose invocation had no refused bridge call. Opt
  `cache: false`, a ctx with `invocation.dryRun`, a node without the cache or an unreadable path bypass it
  (`cache: :bypass`). Such a handler's bridge is read-only (`cached: true` in the bridge context) whether it hits
  or not.

  The bridge context of each invocation carries its hook, the variant's op allowlist and per-invocation limits
  (03 §5.3, §5.4), the event chain and depth, the script slug, the deployment, the idempotency key and the app user.

  Introspection (the `script_handlers.*` / `script_breakers.*` Ops): `installed/1`, `breakers/1`,
  `reset_breaker/3`, `stats/1`, merged over the scripts nodes.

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
      target = %{deployment_id, version_key, scv_id, capabilities: [cap], on_behalf_of: member_id | nil,
                 grants: granted_caps | nil,     # the approved manifest: fine-grained bridge checks (03 §9.4)
                 runtime: :elixir | :external | nil,   # :elixir runs a loaded Elixir hook in-process (03 §13)
                 external: map, number: n}       # :external: the hook is sent to an integration (12 §5)
  """
  use Supervisor

  alias Ket.{ConfigVars, Error}
  alias Ket.Flags.Hash

  alias Ket.Scripts.{
    BranchRouting,
    Bridge,
    ElixirHooks,
    External,
    HookCatalog,
    Observe,
    Runtime,
    Schedules
  }

  alias Ket.Scripts.Bridge.Events
  alias Ket.Scripts.Dispatch.{Breaker, Cache, DurableBuffer, Effects, Registry, Result, Stats}
  alias Ket.Scripts.Jobs.Invoke

  @background Ket.Scripts.Dispatch.Background
  # 03 §6.2 rule 6: the floor under the hook's p50
  @min_budget_ms 2
  # erpc slack past an invocation's deadline (the Runtime's own Finch slack is 5 s)
  @remote_slack_ms 6_000

  @doc "Starts the registry tables and the bounded `.background` supervisor; `boot` is the `Ket.Config` list."
  def start_link(boot), do: Supervisor.start_link(__MODULE__, boot, name: __MODULE__)

  @impl true
  def init(boot) do
    # owned by this supervisor: they live as long as dispatch does
    Registry.create()
    Breaker.create()
    Stats.create()
    # nodes without the dispatcher forward to the members of this group
    :ok = Ket.Cluster.join(:scripts)
    bound = 2 * Keyword.fetch!(boot, :workerd_procs) * Keyword.fetch!(boot, :scripts_max_inflight)

    # script_invocations / script_logs / ctx captures (03 §14)
    writer =
      if Application.get_env(:ket, Observe, [])[:writer] == false,
        do: [],
        else: [Observe.Writer]

    # the hook output cache (03 §6.4) lives where the handlers run
    Supervisor.init(
      [{Task.Supervisor, name: @background, max_children: bound} | Cache.children()] ++ writer,
      strategy: :one_for_one
    )
  end

  @doc """
  Installs (or atomically replaces) the handler registry of `env_id`:
  `%{version, project_id, org_id, hooks: %{hook_id => [handler]}}`, sync and `.background` ids side by side.
  Every hook id must parse (`Ket.Scripts.HookCatalog.parse_id/1`) and every `schedules.cron` handler must carry a
  valid `schedule` (`Ket.Scripts.Schedules.validate_hooks/1`), else nothing is installed. The scheduler syncs
  `script_schedules` from the installed registry on its next tick.
  """
  @spec install(String.t(), map()) :: :ok | {:error, Error.t()}
  def install(env_id, %{hooks: hooks} = registry) when is_map(hooks) do
    with :ok <- Schedules.validate_hooks(hooks), do: Registry.install(env_id, registry)
  end

  def install(env_id, registry), do: Registry.install(env_id, registry)

  @doc "Whether `env_id` has an `events.trigger` handler (either variant) for event `name`. O(1), for ingest."
  @spec subscribed?(String.t(), String.t()) :: boolean()
  defdelegate subscribed?(env_id, name), to: Registry

  @doc """
  The event names of `env_id` with a durable `events.trigger.background:<name>` handler (a `MapSet`), `nil` when
  none: what the hook WAL consumer reads per record (03 §10.1).
  """
  @spec durable_events(String.t()) :: MapSet.t() | nil
  defdelegate durable_events(env_id), to: Registry

  @doc "Whether any env has a durable event hook (the hook WAL consumer skips the WAL while none has)."
  @spec durable_any?() :: boolean()
  defdelegate durable_any?, to: Registry

  @doc "Whether this node's registry finished its boot load (until then a missing env may just not be loaded yet)."
  @spec registry_ready?() :: boolean()
  defdelegate registry_ready?, to: Registry, as: :ready?

  @doc "The handlers of `hook_id` in `env_id` (priority order), `[]` when none."
  @spec handlers(String.t(), String.t()) :: [map()]
  defdelegate handlers(env_id, hook_id), to: Registry

  @doc """
  The sync hooks of keyed family `family` in `env_id`'s registry: `[{key, [handler]}]` sorted by key (the env set's
  handlers, without branch routing). Custom journey nodes read their definitions (`node`) here (05 §11.1.1).
  """
  @spec keyed(String.t(), String.t()) :: [{String.t(), [map()]}]
  def keyed(env_id, family) do
    case Registry.entry(env_id) do
      nil ->
        []

      {_, compiled} ->
        for {id, {^family, :sync, hs}} <- Enum.sort(compiled.hooks),
            [_, key] <- [String.split(id, ":", parts: 2)],
            do: {key, hs}
    end
  end

  @doc "`[{hook_id, handler}]` of the sync `http.route:<METHOD> <path>` hooks the script `script` (slug) handles."
  @spec routes(String.t(), String.t()) :: [{String.t(), map()}]
  defdelegate routes(env_id, script), to: Registry

  @doc """
  Dispatches `hook_id` in `env_id`. `ctx_fun` (0-arity, returns the JSON ctx) is called only when there are
  handlers. `:none` when there are none; otherwise see the moduledoc for each variant's return.

  Opts: `:trigger_id` (required: what fired the hook, e.g. the event uuid; seeds the idempotency key, sampling and
  the canary bucket of anonymous calls), `:user` (user or anonymous id: sticky canary), `:deadline_ms` (the caller's
  remaining budget), `:request_id`, `:script` (run only that script's handlers: `/c/v1/fn/<script>`), `:script_id` (the same by `scr_` id: a
  custom AI provider's attached script, 04 §4.4), `:chain` (`(ctx, result, effects -> ctx)`, effect hooks) and `:on_effects`
  (`([effect] -> any)`: applies a `.background` handler's validated effects through the owning context).
  """
  @spec run(String.t(), String.t(), (-> map()), keyword()) ::
          :none | :ok | {:ok, map()} | {:error, Error.t()} | Task.t()
  def run(env_id, hook_id, ctx_fun, opts) do
    case Registry.lookup(env_id, hook_id) do
      nil ->
        :none

      {family_id, variant, handlers, env} ->
        handlers
        |> routed(env_id, hook_id, env, opts)
        |> select(hook_id, opts)
        |> route(env_id, hook_id, {family_id, variant, env}, ctx_fun, opts)
    end
  end

  defp route([], _env_id, _hook_id, _entry, _ctx_fun, _opts), do: :none

  defp route(hs, env_id, hook_id, {family_id, variant, env}, ctx_fun, opts) do
    {:ok, family} = HookCatalog.family(family_id)

    cond do
      family.always_durable? ->
        enqueue(env_id, hook_id, ctx_fun, opts)

      variant == :background ->
        {durable, rest} = Enum.split_with(hs, &(&1[:durable] == true))
        ctx_fun = buffer(durable, env_id, hook_id, {family, env}, ctx_fun, opts)

        if rest == [],
          do: :ok,
          else: deliver(rest, env_id, hook_id, {family_id, variant, env}, ctx_fun, opts)

      true ->
        deliver(hs, env_id, hook_id, {family_id, variant, env}, ctx_fun, opts)
    end
  end

  defp deliver(hs, env_id, hook_id, {family_id, variant, env}, ctx_fun, opts) do
    entry = {family_id, variant, hs, env}

    if local?(),
      do: dispatch(env_id, hook_id, entry, ctx_fun, opts),
      else: forward(env_id, hook_id, entry, ctx_fun, opts)
  end

  # durable `.background` handlers become jobs (03 §10.1); durable event hooks run from the WAL consumer instead
  defp buffer([], _env_id, _hook_id, _entry, ctx_fun, _opts), do: ctx_fun
  defp buffer(_, _env_id, _hook_id, {%{id: "events.trigger"}, _}, ctx_fun, _opts), do: ctx_fun

  defp buffer(durable, env_id, hook_id, {_family, env}, ctx_fun, opts) do
    ctx = ctx_fun.()
    DurableBuffer.add(for h <- durable, do: job_args(env_id, hook_id, h, env, ctx, opts))
    fn -> ctx end
  end

  # step 1b (03 §21.7): branch flags in scope of this hook swap handlers for branch deployments'.
  # shortcut: a forwarded invocation is routed on both nodes (the result is the same; exposures dedupe per node)
  defp routed(handlers, env_id, hook_id, env, opts) do
    case env[:routing][hook_id] do
      {_, _, per_slug} -> BranchRouting.select(env_id, handlers, per_slug, opts[:user])
      nil -> handlers
    end
  end

  @doc """
  The handlers `hook_id` would run in `env_id` for opts `:user`, `:script` and `:origin` (`run/4`'s selection,
  branch routing included), `[]` when none; nothing is invoked.
  """
  @spec resolve(String.t(), String.t(), keyword()) :: [map()]
  def resolve(env_id, hook_id, opts \\ []) do
    case Registry.lookup(env_id, hook_id) do
      {_, _, handlers, env} ->
        handlers |> routed(env_id, hook_id, env, opts) |> select(hook_id, opts)

      nil ->
        []
    end
  end

  defp select(handlers, hook_id, opts) do
    handlers
    |> only(opts[:script])
    |> only_id(opts[:script_id])
    |> not_in_chain(hook_id, opts[:origin])
  end

  defp only(handlers, nil), do: handlers

  defp only(handlers, scripts) when is_list(scripts),
    do: Enum.filter(handlers, &(&1.script in scripts))

  defp only(handlers, script), do: Enum.filter(handlers, &(&1.script == script))

  defp only_id(handlers, nil), do: handlers
  defp only_id(handlers, id), do: Enum.filter(handlers, &(&1[:script_id] == id))

  defp not_in_chain(handlers, _hook, nil), do: handlers

  defp not_in_chain(handlers, hook, %{chain: chain}) do
    path = Events.normalize(hook)
    Enum.reject(handlers, &((&1.script <> "|" <> path) in chain))
  end

  @doc """
  The loop-protection origin of a script-emitted event from its properties (`$script_depth`, `$script_chain`,
  `Ket.Scripts.Bridge.Events`), for `run/4`'s `:origin` opt; `nil` for any other event. `key_kind` is the ingest
  key kind of the event (the fan-out ctx's `key_kind`): script events come through server-key ingest, so only a
  `:sk` event is trusted; a public-key (end user) event could forge its chain to skip handlers, or its depth to
  break them.
  """
  @spec origin(map(), :pk | :sk) :: %{depth: pos_integer(), chain: [String.t()]} | nil
  def origin(%{"$script_depth" => d} = props, :sk) when is_integer(d) do
    chain = props["$script_chain"]
    %{depth: d, chain: if(is_list(chain), do: Enum.filter(chain, &is_binary/1), else: [])}
  end

  def origin(_props, _key_kind), do: nil

  # this node runs the dispatcher (the `scripts` role)
  defp local?, do: Process.whereis(__MODULE__) != nil

  # --- forwarding to a scripts node --------------------------------------------------------------------------

  defp scripts_node(trigger) do
    case Ket.Cluster.members(:scripts) do
      [] -> nil
      nodes -> Enum.at(nodes, :erlang.phash2(trigger, length(nodes)))
    end
  end

  defp forward(env_id, hook_id, {family_id, variant, handlers, _env}, ctx_fun, opts) do
    {:ok, family} = HookCatalog.family(family_id)
    node = scripts_node(opts[:trigger_id])

    cond do
      node == nil ->
        no_scripts_node(family, variant, handlers)

      variant == :background ->
        :erpc.cast(node, __MODULE__, :run_remote, [env_id, hook_id, ctx_fun.(), opts])
        :ok

      family.request_path? ->
        remote(node, family, handlers, [env_id, hook_id, ctx_fun.(), opts])

      true ->
        ctx = ctx_fun.()
        Task.async(fn -> remote(node, family, handlers, [env_id, hook_id, ctx, opts]) end)
    end
  end

  defp remote(node, family, handlers, [_, _, _, opts] = args) do
    v = HookCatalog.variant(family, :sync)

    timeout =
      (opts[:deadline_ms] || v.decide_max_timeout_ms || v.max_timeout_ms) + @remote_slack_ms

    try do
      :erpc.call(node, __MODULE__, :run_remote, args, timeout)
    catch
      _, _ -> fold(for(h <- handlers, do: {h, {:error, :rejected}}), v)
    end
  end

  defp no_scripts_node(family, variant, handlers) do
    v = HookCatalog.variant(family, variant)
    outs = for h <- handlers, do: {h, {:error, :rejected}}

    cond do
      variant == :background -> :ok
      family.request_path? -> fold(outs, v)
      true -> Task.async(fn -> fold(outs, v) end)
    end
  end

  @doc false
  # the receiving end of a forwarded invocation: the same run, with post-ack sync inline (the caller's task awaits)
  def run_remote(env_id, hook_id, ctx, opts) do
    case run(env_id, hook_id, fn -> ctx end, Keyword.put(opts, :inline, true)) do
      :none -> {:ok, %{results: [], effects: [], failures: []}}
      other -> other
    end
  end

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
      variant == :background -> background(handlers, ctx_fun, s)
      family.request_path? or opts[:inline] -> sync(handlers, ctx_fun, s)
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
  `{:error, %Ket.Error{code: :unavailable}}` on a node without the dispatcher. `:inv_id` names the invocation
  (only with `:script`, whose one handler it is).
  """
  @spec run_job(String.t(), String.t(), (-> map()), keyword()) ::
          :none | {:ok, map()} | {:error, Error.t()}
  def run_job(env_id, hook_id, ctx_fun, opts) do
    {:ok, %{family: family_id, variant: :sync, key: key}} = HookCatalog.parse_id(hook_id)
    {:ok, %{always_durable?: true} = family} = HookCatalog.family(family_id)
    alias_id = family_id <> ".background" <> if(key, do: ":" <> key, else: "")

    entries =
      for id <- [hook_id, alias_id],
          {f, v, hs, env} <- List.wrap(Registry.lookup(env_id, id)),
          hs <- [hs |> routed(env_id, id, env, opts) |> select(id, opts)],
          hs != [],
          do: {id, {f, v, hs, env}}

    cond do
      entries == [] ->
        :none

      local?() ->
        durable_job(env_id, family, entries, ctx_fun, opts)

      # a jobs node without the scripts role hands the job's invocations to a scripts node
      node = scripts_node(opts[:trigger_id]) ->
        ctx = ctx_fun.()

        try do
          :erpc.call(node, __MODULE__, :run_job, [env_id, hook_id, fn -> ctx end, opts], 905_000)
        catch
          _, _ -> {:error, Error.new(:unavailable, "the scripts node did not answer")}
        end

      true ->
        {:error, Error.new(:unavailable, "no node runs scripts")}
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
        v: v,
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

  # --- durable (03 §10) ---------------------------------------------------------------------------------------

  @doc """
  Enqueues always-durable hook `hook_id` (the plain id): one `Ket.Scripts.Jobs.Invoke` job (queue `scripts`) per
  handler of the plain id and of its `.background` alias, inserted before it returns, so the call site may move on
  once it has `:ok`. `:none` without handlers; `{:error, %Ket.Error{code: :unavailable}}` when the insert failed
  (the app DB is down: `[:ket, :scripts, :hook, :dropped]`). Opts as `run/4`; `:trigger_id` seeds the idempotency
  key.
  """
  @spec enqueue(String.t(), String.t(), (-> map()), keyword()) ::
          :none | :ok | {:error, Error.t()}
  def enqueue(env_id, hook_id, ctx_fun, opts) do
    {:ok, %{family: family_id, key: key}} = HookCatalog.parse_id(hook_id)
    suffix = if key, do: ":" <> key, else: ""

    ids =
      Enum.filter(
        [family_id <> suffix, family_id <> ".background" <> suffix],
        &(handlers(env_id, &1) != [])
      )

    if ids == [] do
      :none
    else
      ctx = ctx_fun.()
      args = Enum.flat_map(ids, &durable_jobs(env_id, &1, ctx, opts))

      if Invoke.spill(args, :scripts) == length(args),
        do: :ok,
        else: {:error, Error.new(:unavailable, "durable hook jobs could not be stored")}
    end
  end

  @doc """
  The `Ket.Scripts.Jobs.Invoke` args of every durable handler of `hook_id` in `env_id` (`durable: true` on a
  `.background` id, every handler of an always-durable family) for one trigger, `[]` when none. The canary pick is
  made here (03 §9.5) and kept across retries; prefilter, sampling and the breaker apply when the job runs. Opts:
  `:trigger_id` (required), `:user`, `:origin`, `:script`, `:idempotency_key`.

  Args (03 §10.2): `inv`, `key` (the idempotency key, `sha256(hook ‖ trigger ‖ dpl)` unless given), `env`, `prj`,
  `org`, `scr` (script id), `script` (slug), `dpl`, `scv`, `hook`, `trigger`, `user`, `ctx`, `ctx_ref`, `depth`,
  `chain`, `t0` (epoch ms).
  """
  @spec durable_jobs(String.t(), String.t(), map(), keyword()) :: [map()]
  def durable_jobs(env_id, hook_id, ctx, opts) do
    case Registry.lookup(env_id, hook_id) do
      {family_id, variant, handlers, env} ->
        {:ok, family} = HookCatalog.family(family_id)

        for h <- handlers |> routed(env_id, hook_id, env, opts) |> select(hook_id, opts),
            family.always_durable? or (variant == :background and h[:durable] == true),
            do: job_args(env_id, hook_id, h, env, ctx, opts)

      nil ->
        []
    end
  end

  defp job_args(env_id, hook_id, h, env, ctx, opts) do
    trigger = Keyword.fetch!(opts, :trigger_id)
    t = target(h, %{env_id: env_id, user: opts[:user], trigger: trigger})
    origin = opts[:origin] || %{}

    %{
      "inv" => Ket.ID.generate("inv"),
      "key" =>
        opts[:idempotency_key] || Runtime.idempotency_key(hook_id, trigger, t.deployment_id || ""),
      "env" => env_id,
      "prj" => env.project_id,
      "org" => env.org_id,
      "scr" => h.script_id,
      "script" => h.script,
      "dpl" => t.deployment_id,
      "scv" => t.scv_id,
      "hook" => hook_id,
      "trigger" => trigger,
      "user" => opts[:user],
      "ctx" => ctx,
      "ctx_ref" => nil,
      "depth" => Map.get(origin, :depth, 0),
      "chain" => Map.get(origin, :chain, []),
      "t0" => System.os_time(:millisecond)
    }
  end

  @doc """
  Runs one durable invocation (`durable_jobs/4` args, ctx inline) as attempt `attempt` (1-based; the ctx's
  `invocation.attempt`), with the durable timeouts (default 30 s, at most 15 min) and limits. It runs the handler of
  the args' script on the args' deployment while the registry still has it, else the script's current version (03
  §10.2: a deployment rolled back, quarantined or replaced is gone from the registry).

  `:ok` (succeeded, or skipped by prefilter or sampling), `{:error, status}` (the caller retries: the job fails, the
  WAL consumer hands it to Oban; `{:retry_after, status, seconds}` when an external tool asked to wait, 12 §5.3) or `{:cancel, :deployment_gone}` (the script has no durable handler for the hook
  any more). A node without the dispatcher runs it on a scripts node; with none it is `{:error, :rejected}`.
  """
  @spec run_durable(map(), pos_integer()) :: :ok | {:error, atom() | tuple()} | {:cancel, atom()}
  def run_durable(%{"env" => _, "hook" => _} = a, attempt) do
    cond do
      local?() ->
        durable_local(a, attempt)

      node = scripts_node(a["trigger"]) ->
        try do
          :erpc.call(node, __MODULE__, :run_durable, [a, attempt], 900_000 + @remote_slack_ms)
        catch
          _, _ -> {:error, :rejected}
        end

      true ->
        {:error, :rejected}
    end
  end

  defp durable_local(a, attempt) do
    with {family_id, variant, hs, env} <- Registry.lookup(a["env"], a["hook"]),
         %{} = h <- durable_handler(hs, env, a),
         {:ok, family} <- HookCatalog.family(family_id),
         %{} = v <- durable_variant(family, variant) do
      t = pinned(h, a["dpl"])
      origin = %{depth: a["depth"] || 0, chain: a["chain"] || []}
      ctx = invocation(a["ctx"] || %{}, attempt, t, origin.depth)

      s = %{
        env_id: a["env"],
        env: env,
        hook: a["hook"],
        family: family,
        variant: variant,
        trigger: a["trigger"],
        user: a["user"],
        opts: [idempotency_key: a["key"], origin: origin, attempt: attempt],
        class: :durable,
        v: v,
        allowed: v.effects_allowed,
        # shortcut: durable effects are validated, not applied; an effect sink stored with the job (an MFA) lands
        # with the first durable call site that emits effects
        sink: fn _ -> :ok end,
        deadline: now_ms() + sync_timeout(h, v)
      }

      durable_call(h, t, ctx, s)
    else
      _ -> {:cancel, :deployment_gone}
    end
  end

  defp durable_call(h, t, ctx, s) do
    cond do
      not passes?(h, ctx, s) ->
        skip(h, t, s, :filtered)
        :ok

      not Breaker.allow?({t.deployment_id, s.hook}) ->
        skip(h, t, s, :circuit_open)

      true ->
        case invoke(h, t, ctx, s) do
          {:ok, _, _} -> :ok
          {:error, _} = error -> error
        end
    end
  end

  # a retry keeps the deployment it was routed to (a branch one, 03 §21.7) while the registry has it, else the
  # script's env-set handler
  defp durable_handler(hs, env, a) do
    dpl = a["dpl"]

    Enum.find(
      hs ++ Registry.branch_handlers(env, a["hook"]),
      &(&1.script_id == a["scr"] and
          (&1.stable.deployment_id == dpl or
             (&1[:canary] != nil and &1.canary.deployment_id == dpl)))
    ) || Enum.find(hs, &(&1.script_id == a["scr"])) ||
      Enum.find(Registry.branch_handlers(env, a["hook"]), &(&1.script_id == a["scr"]))
  end

  # the plain path of an always-durable family is durable already; `.background` takes the durable timeouts
  defp durable_variant(%{always_durable?: true} = f, variant), do: HookCatalog.variant(f, variant)

  defp durable_variant(f, :background) do
    %{durable: d} = v = HookCatalog.variant(f, :background)

    %{
      v
      | default_timeout_ms: d.default_timeout_ms,
        max_timeout_ms: d.max_timeout_ms,
        limits: d.limits
    }
  end

  defp durable_variant(_f, :sync), do: nil

  # 03 §10.2: a retry keeps its deployment while the registry has it (stable or canary), else the current stable.
  # shortcut: registry membership stands in for the deployment's rolled_back/quarantined status until #52 stores it
  defp pinned(h, dpl),
    do: Enum.find([h.stable, h[:canary]], h.stable, &(&1 != nil and &1.deployment_id == dpl))

  defp invocation(ctx, attempt, t, depth) do
    inv =
      Map.merge(ctx["invocation"] || %{}, %{
        "attempt" => attempt,
        "deployment" => t.deployment_id,
        "depth" => depth
      })

    Map.put(ctx, "invocation", inv)
  end

  # --- sync --------------------------------------------------------------------------------------------------

  defp sync(handlers, ctx_fun, s) do
    v = HookCatalog.variant(s.family, :sync)

    timeout =
      handlers
      |> Enum.map(&sync_timeout(&1, v))
      |> Enum.max()
      |> min(s.opts[:deadline_ms] || v.decide_max_timeout_ms || v.max_timeout_ms)

    s =
      Map.merge(s, %{
        class: if(s.family.request_path?, do: :request, else: :post_ack),
        v: v,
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
    |> Enum.map(&async_call(&1, ctx, s))
    |> Task.await_many(:infinity)
  end

  # the request's trace follows each handler into its task (13 §13.2)
  defp async_call(h, ctx, s) do
    trace = Ket.Trace.ctx()
    Task.async(fn -> Ket.Trace.child(trace, fn -> {h, call(h, ctx, s)} end) end)
  end

  defp fold(outs, v) do
    Enum.reduce_while(outs, {:ok, %{results: [], effects: [], failures: []}}, fn
      {_, {:ok, r, e}}, {:ok, acc} ->
        results = if r == nil, do: acc.results, else: acc.results ++ [r]
        {:cont, {:ok, %{acc | results: results, effects: acc.effects ++ e}}}

      {h, {:error, status}}, {:ok, acc} ->
        # `hook({onError: "closed"})` only where the family allows it
        if v.fail_mode == :closed or (h[:fail_mode] == :closed and v.allow_fail_closed?),
          do: {:halt, {:error, failed(h, status)}},
          else:
            {:cont,
             {:ok, %{acc | failures: acc.failures ++ [%{script: h.script, status: status}]}}}

      {_, :filtered}, acc ->
        {:cont, acc}
    end)
  end

  defp failed(h, {:retry_after, status, seconds}) do
    e = failed(h, status)
    %{e | details: Map.put(e.details, :retry_after, seconds)}
  end

  defp failed(h, status),
    do:
      Error.new(:hook_failed, "hook handler failed: #{status}", %{
        status: status,
        script: h.script
      })

  @doc """
  The Oban backoff of a hook job (03 §10.2): `min(2^attempt × 5 s, 1 h)` and up to 5 s of jitter, or the wait an
  external tool asked for with `Retry-After` when that is longer (12 §5.3).
  """
  @spec backoff(Oban.Job.t()) :: pos_integer()
  def backoff(%Oban.Job{attempt: n} = job) do
    max(min(trunc(:math.pow(2, n) * 5), 3_600), asked(job.unsaved_error)) + :rand.uniform(5)
  end

  defp asked(%{reason: %Oban.PerformError{reason: {:error, reason}}}) do
    case reason do
      {:retry_after, _status, s} -> s
      %Error{details: %{retry_after: s}} when is_integer(s) -> s
      _ -> 0
    end
  end

  defp asked(_), do: 0

  defp call(h, ctx, s) do
    # 13 §15.1 `script.resolve`: the deployment pick (canary, prefilter, sampling, breaker)
    case Ket.Trace.span("script.resolve", fn -> admit(h, ctx, s) end) do
      # a canary target carries its own version's cache options (03 §6.4)
      {:ok, t} -> cached(Map.merge(h, t[:cache] || %{}), t, ctx, s)
      {:skip, status, t} -> skip(h, t, s, status)
    end
  end

  # 03 §6.4: a sync handler with `deps` answers from the hook output cache while its ctx paths are unchanged
  defp cached(%{deps: deps} = h, t, ctx, %{variant: :sync, sink: :return} = s)
       when is_list(deps) do
    if s.family.cacheable?,
      do: lookup(h, t, ctx, s, cache_key(h, t, ctx, s)),
      else: invoke(h, t, ctx, s)
  end

  defp cached(h, t, ctx, s), do: invoke(h, t, ctx, s)

  defp lookup(h, t, ctx, s, {:ok, key}) do
    case Cache.get(key) do
      {result, effects} ->
        hit(h, t, Map.put(s, :cache, :hit), result, effects)

      nil ->
        Cache.count(s.env_id, s.hook, :miss)
        invoke(h, t, ctx, Map.merge(s, %{cache: :miss, cache_key: key}))
    end
  end

  defp lookup(h, t, ctx, s, :bypass) do
    Cache.count(s.env_id, s.hook, :bypass)
    invoke(h, t, ctx, Map.put(s, :cache, :bypass))
  end

  defp cache_key(h, t, ctx, s) do
    with false <- s.opts[:cache] == false,
         false <- match?(%{"invocation" => %{"dryRun" => true}}, ctx),
         true <- Cache.running?(),
         {:ok, key} <- Cache.key(h, t, ctx, s) do
      {:ok, key}
    else
      _ -> :bypass
    end
  end

  # the cached effects go through the same validation and sink as an invocation's
  defp hit(h, t, s, result, effects) do
    t0 = System.monotonic_time(:microsecond)

    case Effects.apply(s.allowed, effects, s.sink) do
      {:ok, effects} ->
        Cache.count(s.env_id, s.hook, :hit)
        record(h, t, s, :ok, System.monotonic_time(:microsecond) - t0, %{})
        {:ok, result, effects}

      {:error, status} ->
        record(h, t, s, status, 0, %{})
        {:error, status}
    end
  end

  # never cached (03 §6.4): a failure, an invocation a bridge call failed in (even one the script caught: a
  # fallback is not the answer), or one whose deps changed while it ran (its result belongs to the new values)
  defp store(%{cache_key: key} = s, {h, t, ctx, inv}, {:ok, result, effects}, {:ok, %{} = resp}) do
    if not failed?(resp, inv) and Cache.key(h, t, ctx, s) == {:ok, key},
      do: Cache.put(key, s.env_id, h[:script_id], {result, effects}, Cache.ttl_ms(h))
  end

  defp store(_s, _call, _out, _resp), do: :ok

  defp failed?(resp, inv) do
    # the script's own `utils.trace` spans (13 §23) are not bridge calls
    spans = resp["spans"] |> List.wrap() |> Enum.reject(&match?(%{"kind" => "user"}, &1))

    # the shim keeps at most 256 spans: a call past them is unseen here
    Bridge.failed?(inv) or
      Enum.any?(spans, &(not match?(%{"status" => "ok"}, &1))) or
      length(spans) < (get_in(resp, ["bridge", "calls"]) || 0)
  end

  # --- .background -------------------------------------------------------------------------------------------

  defp background(handlers, ctx_fun, s) do
    v = HookCatalog.variant(s.family, :background)
    ctx = ctx_fun.()

    s =
      Map.merge(s, %{
        class: :background,
        v: v,
        allowed: v.effects_allowed,
        sink: s.opts[:on_effects] || fn _ -> :ok end
      })

    # durable handlers never get here: `route/6` made them jobs
    Enum.each(
      handlers,
      &launch(&1, ctx, s, min(&1[:timeout_ms] || v.default_timeout_ms, v.max_timeout_ms))
    )
  end

  defp launch(h, ctx, s, timeout) do
    case admit(h, ctx, s) do
      {:skip, status, t} ->
        skip(h, t, s, status)

      {:ok, t} ->
        started =
          (not js?(t) or headroom?(:background)) and
            match?(
              {:ok, _},
              Task.Supervisor.start_child(@background, fn ->
                invoke(h, t, ctx, Map.put(s, :deadline, now_ms() + timeout))
              end)
            )

        unless started do
          # gives a wasted half-open probe back
          Breaker.record({t.deployment_id, s.hook}, :shed)
          skip(h, t, s, :shed)
        end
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
    record(h, t, s, status, 0, %{})
    if status == :filtered, do: :filtered, else: {:error, status}
  end

  # 13 §15.1: one `script <slug> <hook>` span per handler run, linked to its invocation record (13 §15.5)
  defp invoke(h, t, ctx, s) do
    # `:inv_id`: a caller that links to the invocation (a dashboard action) names it; one handler per run there
    inv = s.opts[:inv_id] || Ket.ID.generate("inv")

    Ket.Trace.span("script #{h.script} #{s.hook}", fn ->
      Ket.Trace.link("script_invocation", inv, parent: h[:script_id])
      run_invoke(h, t, ctx, s, inv)
    end)
  end

  defp run_invoke(h, t, ctx, s, inv) do
    t0 = System.monotonic_time(:microsecond)
    remaining = s.deadline - now_ms()

    {out, resp} =
      cond do
        remaining < @min_budget_ms + Stats.p50_ms(t.deployment_id, s.hook) ->
          Stats.decay(t.deployment_id, s.hook)
          {{:error, :rejected}, nil}

        s.class == :post_ack and js?(t) and not headroom?(:post_ack) ->
          {{:error, :shed}, nil}

        true ->
          resp = request(h, t, ctx, s, remaining, inv)
          {outcome(resp, s), resp}
      end

    status =
      case out do
        {:ok, _, _} -> :ok
        {:error, {:retry_after, st, _}} -> st
        {:error, st} -> st
      end

    Breaker.record({t.deployment_id, s.hook}, status)
    store(s, {h, t, ctx, inv}, out, resp)

    record(h, t, s, status, System.monotonic_time(:microsecond) - t0, %{
      inv_id: inv,
      resp: resp,
      ctx: ctx
    })

    out
  end

  # the bridge's authority for this invocation (03 §5.3)
  @limit_class %{
    request: :request_path,
    post_ack: :sync,
    background: :background,
    durable: :durable
  }

  # 12 §5.3: the `webhook-id` is the same for every attempt of one delivery
  defp request(h, %{runtime: :external} = t, ctx, s, remaining, inv) do
    delivery =
      if s.class == :durable or s.opts[:idempotency_key],
        do: External.delivery_id(idempotency_key(t, s)),
        else: inv

    External.invoke(t, %{
      org_id: s.env.org_id,
      project_id: s.env.project_id,
      env_id: s.env_id,
      hook: s.hook,
      result_schema: s.v.result_schema,
      script: h.script,
      trigger: s.trigger,
      inv: inv,
      delivery: delivery,
      ctx: ctx,
      deadline_ms: remaining
    })
  end

  defp request(h, t, ctx, s, remaining, inv) do
    # stable across retries: the shim exposes it as ctx.invocation.idempotencyKey (03 §16)
    idem = idempotency_key(t, s)

    origin = s.opts[:origin] || %{}

    bridge =
      t
      # `grants`: the deployment's approved manifest, for the bridge's fine-grained checks (03 §9.4)
      |> Map.take([:scv_id, :capabilities, :grants, :on_behalf_of])
      |> Map.merge(%{
        env_id: s.env_id,
        project_id: s.env.project_id,
        org_id: s.env.org_id,
        variant: if(s.class == :durable, do: :durable, else: s.variant),
        request_path: s.class == :request,
        hook: s.hook,
        family: s.family.id,
        ops_allowed: s.v.ops_allowed,
        limits: HookCatalog.limits(Map.fetch!(@limit_class, s.class)),
        depth: Map.get(origin, :depth, 0),
        chain: Map.get(origin, :chain, []),
        script: h.script,
        script_id: h[:script_id],
        deployment_id: t.deployment_id,
        idempotency_key: idem,
        app_user: s.user,
        # 03 §6.4: a hook with deps gets read ops only, so a cache hit never skips a side effect
        cached: is_list(h[:deps]),
        # 13 §15.1: bridge ops record their Elixir-side spans (connector checkout/query/decode) into the request's
        # trace; they are answered before the invocation returns, so the request does not wait for them
        trace: Ket.Trace.ctx(wait: false)
      })

    if elixir?(t) do
      with {:ok, ctx} <- elixir_ctx(ctx, s.env_id),
           do:
             ElixirHooks.Runner.invoke(t.version_key, s.hook, ctx,
               deadline_ms: remaining,
               inv: inv,
               load: t[:archive],
               request_id: request_id(s),
               bridge_ctx: Map.put(bridge, :version_key, t.version_key),
               idempotency_key: idem
             )
    else
      Runtime.invoke(t.version_key, s.hook, %{v: 1, env: s.env_id, ctx: ctx},
        deadline_ms: remaining,
        inv: inv,
        request_id: request_id(s),
        bridge_ctx: bridge,
        idempotency_key: idem,
        # ctx.config, sent by reference once the process has it (03 §4.3)
        config: config(s.env_id)
      )
    end
  end

  defp idempotency_key(t, s),
    do:
      s.opts[:idempotency_key] ||
        Runtime.idempotency_key(s.hook, s.trigger, t.deployment_id || "")

  # without a snapshot (app DB unreachable) the body has no config and the shim asks the bridge's config.get,
  # which reports the failure to the script
  defp config(env_id) do
    ConfigVars.snapshot(env_id)
  rescue
    _ -> nil
  end

  # 03 §13: the JSON-shaped ctx JS gets (string keys, ctx.config), not the call site's atom-keyed map
  defp elixir_ctx(ctx, env_id) do
    case Jason.encode(Map.put(ctx, :config, config(env_id))) do
      {:ok, json} -> {:ok, Jason.decode!(json)}
      {:error, _} -> {:error, Error.new(:invalid_input, "the hook ctx is not JSON")}
    end
  end

  # 03 §13: an Elixir hook target runs in this BEAM, not on the workerd pool
  defp elixir?(t), do: Map.get(t, :runtime) == :elixir

  # only JS invocations take a slot of the workerd pool
  defp js?(t), do: Map.get(t, :runtime) in [nil, :js]

  # 12 §5.3: what an external tool answered; a durable retry waits as long as it asked
  defp outcome({:ok, %{external: %{status: st, retry_after: wait}}}, s) when st != :ok do
    if wait && s.class == :durable,
      do: {:error, {:retry_after, st, wait}},
      else: {:error, st}
  end

  # 03 §4.1: effects of a handler that threw are discarded
  defp outcome({:ok, %{"error" => _}}, _s), do: {:error, :error}

  # rule 7: an invalid result fails the handler before its effects reach the call site; 13 §15.1 `script.result`
  # (the result against the hook's schema) and `script.validate` (effects against grants and the hook's allowlist)
  defp outcome({:ok, resp}, s) do
    if Ket.Trace.span("script.result", fn -> Result.valid?(s.v.result_schema, resp["result"]) end) do
      apply = fn -> Effects.apply(s.allowed, resp["effects"] || [], s.sink) end

      with {:ok, effects} <- Ket.Trace.span("script.validate", apply),
           do: {:ok, resp["result"], effects}
    else
      {:error, :invalid_result}
    end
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

  # the request a handler runs on: the caller's word, else the trace of this process (13 §17.1 reverse link)
  defp request_id(s), do: s.opts[:request_id] || Ket.Trace.request_id()

  # the 13 §16.2 `scripts.*` variables of the request's trace
  defp trace_vars(h, s, status, us) do
    if Ket.Trace.recording() do
      ids = List.wrap(h[:script_id])
      Ket.Trace.var_update("scripts.ids", ids, &Enum.uniq(&1 ++ ids))
      Ket.Trace.var_update("scripts.hooks", [s.hook], &Enum.uniq(&1 ++ [s.hook]))
      Ket.Trace.var_update("scripts.count", 1, &(&1 + 1))
      err = if status in [:ok, :filtered], do: 0, else: 1
      Ket.Trace.var_update("scripts.errors", err, &(&1 + err))
      Ket.Trace.var_update("scripts.max_ms", div(us, 1000), &max(&1, div(us, 1000)))
    end
  end

  defp record(h, t, s, status, us, extra) do
    trace_vars(h, s, status, us)

    # a cache hit's duration says nothing about the script: it stays out of the p50 (rule 6)
    Stats.record(
      s.env_id,
      s.hook,
      t.deployment_id,
      status,
      if(s[:cache] == :hit, do: 0, else: us)
    )

    Observe.record(
      Map.merge(extra, %{
        env_id: s.env_id,
        org_id: s.env.org_id,
        project_id: s.env.project_id,
        hook: s.hook,
        family: s.family.id,
        variant: s.variant,
        class: s[:class],
        status: status,
        script: h.script,
        script_id: h[:script_id],
        deployment_id: t.deployment_id,
        scv_id: t[:scv_id],
        version_key: t[:version_key],
        capabilities: t[:capabilities] || [],
        trigger_id: s.trigger,
        runtime: Map.get(t, :runtime) || :js,
        user: s.user,
        request_id: request_id(s),
        attempt: s.opts[:attempt],
        cache: s[:cache],
        duration_us: us
      })
    )
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # --- registry reload and introspection (the script_handlers / script_breakers Ops) --------------------------

  @doc """
  Re-reads `env_id`'s registry from its source and installs it on every node; `:none` from the source removes the
  env's handlers. The source is `Ket.Scripts.Deployments` (the env's live deployments, #52) unless
  `config :ket, Ket.Scripts.Dispatch, registry_source: mod` names another (tests).
  """
  @spec reload(String.t()) ::
          {:ok, %{version: integer() | nil, hooks: non_neg_integer()}} | {:error, Error.t()}
  def reload(env_id) do
    source =
      Application.get_env(:ket, __MODULE__, [])[:registry_source] || Ket.Scripts.Deployments

    reload_from(env_id, source.fetch(env_id))
  end

  defp reload_from(env_id, {:ok, registry}) do
    with :ok <- install(env_id, registry),
         do: {:ok, %{version: registry.version, hooks: map_size(registry.hooks)}}
  end

  # clear the row rather than invent a version: a bumped version would hide a later real install at or below it
  defp reload_from(env_id, :none) do
    :ok = Registry.clear(env_id)
    {:ok, %{version: nil, hooks: 0}}
  end

  @doc """
  The installed registry of `env_id`: `%{version, hooks: [%{hook, family, variant, handlers: [summary]}]}` (no
  compiled prefilter functions), or nil. A summary has `script`, `script_id`, `priority`, `stable` and `canary`
  (`deployment_id`, `version_key`, `scv_id`, `capabilities`), `canary_bp`, `timeout_ms`, `durable`, `fail_mode`,
  `sample`, `prefilter` (whether one is set), `ttl_ms`, `auth`, `cors`, `rate_limit`, for cached hooks (03
  §6.4) `deps` and `cache_ttl_ms`, and for `messaging.provider.send:<slug>` the provider definition `provider`.
  """
  @spec installed(String.t()) :: map() | nil
  def installed(env_id) do
    case Registry.entry(env_id) do
      nil ->
        nil

      {v, compiled} ->
        hooks =
          for {id, {family, variant, hs}} <- Enum.sort(compiled.hooks),
              do: %{
                hook: id,
                family: family,
                variant: variant,
                handlers: Enum.map(hs, &summary/1)
              }

        %{version: v, hooks: hooks}
    end
  end

  @target ~w(deployment_id version_key scv_id capabilities)a

  defp summary(h) do
    h
    |> Map.take(
      ~w(script script_id priority canary_bp timeout_ms durable fail_mode sample ttl_ms auth cors
                    rate_limit schedule deps cache_ttl_ms provider)a
    )
    |> Map.merge(%{
      stable: Map.take(h.stable, @target),
      canary: h[:canary] && Map.take(h.canary, @target),
      prefilter: is_function(h[:prefilter])
    })
  end

  # every (deployment, hook) of the env: breaker keys are global, so the env's own registry scopes them
  defp env_keys(env_id) do
    case Registry.entry(env_id) do
      nil -> []
      {_, compiled} -> compiled_keys(compiled)
    end
  end

  defp compiled_keys(compiled) do
    branch =
      for {id, _} <- Map.get(compiled, :routing, %{}),
          h <- Registry.branch_handlers(compiled, id),
          do: {id, h}

    hooks = for {id, {_, _, hs}} <- compiled.hooks, h <- hs, do: {id, h}

    for {id, h} <- hooks ++ branch,
        t <- [h.stable, h[:canary]],
        t != nil,
        uniq: true,
        do: {t.deployment_id, id}
  end

  @doc """
  The breaker of every `(deployment, hook)` of `env_id`'s registry on each scripts node:
  `[%{deployment_id, hook, nodes: %{node => state}}]` (`Ket.Scripts.Dispatch.Breaker` state maps).
  """
  @spec breakers(String.t()) :: [map()]
  def breakers(env_id) do
    keys = env_keys(env_id)
    states = on_scripts_nodes(:breaker_states, [keys])

    for {d, hook} = k <- keys,
        do: %{
          deployment_id: d,
          hook: hook,
          nodes: Map.new(states, fn {n, by_key} -> {n, Map.fetch!(by_key, k)} end)
        }
  end

  @doc """
  Closes the breaker of `(deployment_id, hook)` on every scripts node; `not_found` unless that pair is in
  `env_id`'s registry.
  """
  @spec reset_breaker(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def reset_breaker(env_id, deployment_id, hook) do
    if {deployment_id, hook} in env_keys(env_id) do
      nodes = on_scripts_nodes(:breaker_reset, [{deployment_id, hook}])
      {:ok, %{deployment_id: deployment_id, hook: hook, nodes: Enum.map(nodes, &elem(&1, 0))}}
    else
      {:error,
       Error.new(:not_found, "no handler of that deployment for that hook in this environment")}
    end
  end

  @doc """
  Per-hook metrics of `env_id` summed over the scripts nodes: `%{hook_id => %{counts: %{status => n},
  cache: %{hit | miss | bypass => n}, p50: %{deployment_id => %{p50_us, samples}}}}` (the largest p50 of the
  nodes; `cache` counts the hook output cache lookups of handlers with `deps`, 03 §6.4).
  """
  @spec stats(String.t()) :: map()
  def stats(env_id) do
    deployments = env_id |> env_keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    :stats
    |> on_scripts_nodes([env_id, deployments])
    |> Enum.map(&elem(&1, 1))
    |> Enum.reduce(%{}, fn per_node, acc ->
      Map.merge(acc, per_node, fn _hook, a, b ->
        %{
          counts: Map.merge(a.counts, b.counts, fn _, x, y -> x + y end),
          cache: Map.merge(a.cache, b.cache, fn _, x, y -> x + y end),
          p50: Map.merge(a.p50, b.p50, fn _, x, y -> if x.p50_us >= y.p50_us, do: x, else: y end)
        }
      end)
    end)
  end

  @doc false
  def node_call(:breaker_states, [keys]), do: Map.new(keys, &{&1, Breaker.state(&1)})
  def node_call(:breaker_reset, [key]), do: Breaker.reset(key)
  def node_call(:stats, [env_id, deployments]), do: Stats.snapshot(env_id, deployments)

  # [{node, result}] of the nodes that answered
  defp on_scripts_nodes(fun, args) do
    nodes = Ket.Cluster.members(:scripts)

    nodes
    |> :erpc.multicall(__MODULE__, :node_call, [fun, args], 5_000)
    |> Enum.zip(nodes)
    |> Enum.flat_map(fn
      {{:ok, r}, n} -> [{n, r}]
      _ -> []
    end)
  end
end
