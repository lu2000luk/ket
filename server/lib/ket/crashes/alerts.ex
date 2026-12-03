defmodule Ket.Crashes.Alerts do
  @moduledoc """
  The `crash.report` call site and the alert evaluator (06 §2.9, §2.10), on edge nodes after the issue writer's
  commit. The pipeline attaches a report (`report/5`) to each grouped occurrence of an env that has `crash.*`
  hooks or alert rules (`wanted?/1`, both O(1) cached reads); the writer keeps at most 10 reports per issue and
  256 per flush and hands them over with the flush's created and regressed issues (`flushed/1`). One task per
  flush (`Ket.Crashes.Alerts.Tasks`, at most 64 at once; past that a flush's alerts are dropped and counted in
  `[:ket, :crashes, :alerts, :dropped]`; `[:ket, :crashes, :alerts, :issue]` marks each processed issue) then, per env (`Ket.Crashes.AlertRules.get/1`) and issue, for each
  report in time order:

    1. the invocation filter (`Ket.Crashes.Settings.report_filter/1`: `min_level`, `new_or_regressed_only`,
       `clients`, `max_per_issue_per_minute` default 60, a per-node counter);
    2. the hooks: `crash.report` (sync, awaited, 5 s default) and its `.background`; for the issue's first report
       of the flush also `crash.issueCreated` / `crash.regressed` when the issue was created / regressed. The ctx
       is `Ket.Crashes.Report.ctx/4`; their effects are applied (`Ket.Crashes.Report`), so `crash.set_priority`
       is the occurrence priority the rules see and `crash.skip_alerts` skips the rules for this occurrence. A
       failed or timed-out hook is logged by dispatch and the defaults stand;
    3. the rules: filters all hold for the occurrence and `any`/`all` conditions hold; each rule fires at most once
       per issue per flush and, through a per-node cache plus Oban uniqueness on `Ket.Crashes.Jobs.Notify`
       (`unique: [period: action_interval_s, keys: [:rule_id, :issue_id, :action]]`, queue `webhooks`), once per
       action interval: one job per action, so the job count is bounded by distinct (rule, issue, interval).

  Counts (`frequency`, `users`, `issue_escalating`, `ctx.issue.occurrences24h` / `users24h` / `newInRelease`) are
  one ClickHouse query per env and flush (`Ket.Crashes.Occurrences.alert_counts/5`), only when hooks or such
  conditions exist; unavailable ClickHouse reads as zero counts.

  `resolved/2` sends PagerDuty `resolve` events when an issue is resolved; `test/3` sends a sample through a rule's
  actions now (Op `crash_alert_rules.test`).
  """
  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{AlertRules, Issue, Normalize, Occurrences, Report}
  alias Ket.Crashes.Jobs.Notify
  alias Ket.Repo
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.Registry

  @tasks Ket.Crashes.Alerts.Tasks
  @rate :ket_crash_report_rate
  @fired :ket_crash_alert_fired
  @hooks ~w(crash.report crash.issueCreated crash.regressed)
  @levels %{"debug" => 0, "info" => 1, "warning" => 2, "error" => 3, "fatal" => 4}
  @max_content 64 * 1024

  @doc "The bounded task supervisor of the edge role."
  def child_spec(_opts),
    do: Supervisor.child_spec({Task.Supervisor, name: @tasks, max_children: 64}, id: __MODULE__)

  @doc false
  def create do
    :ets.new(@rate, [:set, :public, :named_table, write_concurrency: true])
    :ets.new(@fired, [:set, :public, :named_table])
  end

  @doc "Drops past minutes' invocation counters and expired throttle entries (the janitor's sweep)."
  @spec sweep() :: :ok
  def sweep do
    minute = div(System.os_time(:second), 60)
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@rate, [{{{:_, :"$1"}, :_}, [{:<, :"$1", minute}], [true]}])
    :ets.select_delete(@fired, [{{:_, :"$1"}, [{:<, :"$1", now}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Whether occurrences of `env_id` need a report: it has a `crash.*` hook or an enabled alert rule."
  @spec wanted?(String.t()) :: boolean()
  def wanted?(env_id), do: hooked?(env_id) or match?(%{rules: [_ | _]}, AlertRules.get(env_id))

  defp hooked?(env_id),
    do:
      Enum.any?(
        @hooks,
        &(Registry.lookup(env_id, &1) != nil or
            Registry.lookup(env_id, &1 <> ".background") != nil)
      )

  @doc "The report of one grouped occurrence (`event` normalized, `cols` its row, `priority` the default)."
  @spec report(String.t(), String.t(), map(), map(), 1..5) :: map()
  def report(env_id, issue_id, event, cols, priority) do
    user = event["user"] || %{}

    %{
      env_id: env_id,
      issue_id: issue_id,
      crash_id: Ket.ID.encode("crs", cols.uuid),
      ts: DateTime.to_unix(cols.ts, :millisecond),
      release: cols.release,
      level: cols.level,
      handled: cols.handled == 1,
      client: event["client"],
      tags: if(is_map(event["tags"]), do: event["tags"], else: %{}),
      priority: priority,
      app_user_id: user["app_user_id"],
      anonymous_id: user["anonymous_id"],
      verified: cols.identity_verified == 1,
      event: event
    }
  end

  @doc """
  After an issue writer commit: `%{created: [iss], regressed: [iss], reports: %{iss => [report]}}` (reports newest
  first). Runs `process/2` in a task; a no-op without reports or off the edge role.
  """
  @spec flushed(map()) :: :ok
  def flushed(%{reports: reports}) when map_size(reports) == 0, do: :ok

  def flushed(batch) do
    with pid when is_pid(pid) <- Process.whereis(@tasks),
         {:ok, _} <- Task.Supervisor.start_child(@tasks, fn -> process(batch) end) do
      :ok
    else
      nil ->
        :ok

      _ ->
        :telemetry.execute(
          [:ket, :crashes, :alerts, :dropped],
          %{count: map_size(batch.reports)},
          %{}
        )

        :ok
    end
  end

  @doc """
  Runs the hooks and rules of a flushed batch (see the moduledoc). Opts: `:counts`
  (`(env_id, issue_ids, windows, releases) -> {:ok, counts, first_in_release} | {:error, e}`, default
  `Ket.Crashes.Occurrences.alert_counts/4`).
  """
  @spec process(map(), keyword()) :: :ok
  def process(batch, opts \\ []) do
    created = MapSet.new(batch.created)
    regressed = MapSet.new(batch.regressed)

    batch.reports
    |> Enum.group_by(fn {_id, [r | _]} -> r.env_id end)
    |> Enum.each(fn {env_id, issues} -> env(env_id, issues, {created, regressed}, opts) end)
  end

  defp env(env_id, issues, flags, opts) do
    case AlertRules.get(env_id) do
      nil -> :ok
      cfg -> issues(cfg, issues, flags, opts)
    end
  end

  defp issues(cfg, issues, {created, regressed}, opts) do
    ids = Enum.map(issues, &elem(&1, 0))
    rows = Map.new(Repo.all(from(i in Issue, where: i.id in ^ids)), &{&1.id, &1})
    hooked? = hooked?(cfg.env_id)
    {stats, firsts} = counts(cfg, ids, issues, hooked?, opts)

    for {id, rs} <- issues, issue = rows[id] do
      st = %{
        new?: MapSet.member?(created, id),
        regressed?: MapSet.member?(regressed, id),
        stats: Map.get(stats, id, %{}),
        first_in_release: firsts
      }

      issue(cfg, issue, st, Enum.reverse(rs), hooked?)
    end

    :ok
  end

  defp counts(cfg, ids, issues, hooked?, opts) do
    {windows, escalating?} = windows(cfg.rules)

    if hooked? or escalating? or windows != [] do
      releases = for {_, rs} <- issues, r <- rs, r.release != "", uniq: true, do: r.release
      fun = opts[:counts] || (&Occurrences.alert_counts/4)

      case fun.(cfg.env_id, ids, windows, releases) do
        {:ok, counts, firsts} ->
          {counts, firsts}

        {:error, e} ->
          Logger.warning("crash alerts: counts of #{cfg.env_id} unavailable: #{e.message}")
          {%{}, %{}}
      end
    else
      {%{}, %{}}
    end
  end

  # the count windows the rules read, and whether one needs the escalation counts
  defp windows(rules) do
    conditions = Enum.flat_map(rules, & &1.conditions)

    windows =
      for %{"type" => t, "window_s" => w} <- conditions,
          uniq: true,
          do: {if(t == "users", do: "users", else: "count"), w}

    {windows, Enum.any?(conditions, &(&1["type"] == "issue_escalating"))}
  end

  defp issue(cfg, issue, st, rs, hooked?) do
    scope = %{org_id: cfg.org_id, project_id: cfg.project_id}

    {_issue, _fired} =
      rs
      |> Enum.with_index()
      |> Enum.reduce({issue, MapSet.new()}, fn {r, i}, {issue, fired} ->
        {issue, prio, skip?} = hooks(cfg, scope, issue, st, r, {i == 0, hooked?})
        fired = if skip?, do: fired, else: safe_evaluate(cfg, issue, st, r, prio, fired)
        {issue, fired}
      end)

    :telemetry.execute([:ket, :crashes, :alerts, :issue], %{reports: length(rs)}, %{
      env_id: cfg.env_id,
      issue_id: issue.id
    })
  rescue
    e -> Logger.error("crash alerts: issue #{issue.id} failed: #{Exception.message(e)}")
  end

  # -- hooks

  defp hooks(cfg, scope, issue, st, r, {first?, hooked?}) do
    if hooked? and invoke?(cfg.filter, st, r) do
      ids = hook_ids(first?, st)
      ctx = Report.ctx(cfg, issue, st, r)
      opts = [trigger_id: r.crash_id, user: r.app_user_id || r.anonymous_id]
      for id <- ids, do: background(cfg.env_id, scope, issue, id, ctx, opts)

      fx =
        ids
        |> Enum.map(&Dispatch.run(cfg.env_id, &1, fn -> ctx end, opts))
        |> Enum.flat_map(&effects/1)
        |> Report.effects()

      {Report.apply_effects(scope, issue, fx, "crash.report"), fx.priority || r.priority, fx.skip}
    else
      {issue, r.priority, false}
    end
  rescue
    e ->
      Logger.error("crash alerts: crash.report on #{issue.id} failed: #{Exception.message(e)}")
      {issue, r.priority, false}
  end

  # crash.issueCreated / crash.regressed run with the issue's first report of the flush
  defp hook_ids(first?, st) do
    ["crash.report"] ++
      if(first? and st.new?, do: ["crash.issueCreated"], else: []) ++
      if(first? and st.regressed?, do: ["crash.regressed"], else: [])
  end

  # `.background` effects apply to the stored issue when they arrive
  defp background(env_id, scope, issue, id, ctx, opts) do
    apply_later = fn fx -> Report.apply_effects(scope, issue, Report.effects(fx), id) end
    Dispatch.run(env_id, id <> ".background", fn -> ctx end, [on_effects: apply_later] ++ opts)
  end

  defp effects(%Task{} = t), do: effects(Task.await(t, :infinity))
  defp effects({:ok, %{effects: fx}}), do: fx
  defp effects(_), do: []

  defp invoke?(f, st, r) do
    min = f["min_level"]

    (min == nil or Map.get(@levels, r.level, 3) >= @levels[min]) and
      (not f["new_or_regressed_only"] or st.new? or st.regressed?) and
      (f["clients"] == nil or r.client in f["clients"]) and
      rate?(r.issue_id, f["max_per_issue_per_minute"])
  end

  defp rate?(_id, 0), do: false

  defp rate?(id, max) do
    key = {id, div(System.os_time(:second), 60)}
    :ets.update_counter(@rate, key, 1, {key, 0}) <= max
  rescue
    ArgumentError -> true
  end

  # -- rules

  # one bad report must not drop the issue's remaining reports
  defp safe_evaluate(cfg, issue, st, r, prio, fired) do
    evaluate(cfg, issue, st, r, prio, fired)
  rescue
    e ->
      Logger.error("crash alerts: report #{r.crash_id} failed: #{Exception.message(e)}")
      fired
  end

  defp evaluate(cfg, issue, st, r, prio, fired) do
    Enum.reduce(cfg.rules, fired, fn rule, fired ->
      with false <- MapSet.member?(fired, rule.id),
           true <- Enum.all?(rule.filters, &filter?(&1, r)),
           [_ | _] = reasons <- reasons(rule, st, prio) do
        fire(cfg, rule, issue, st, r, prio, reasons)
        MapSet.put(fired, rule.id)
      else
        _ -> fired
      end
    end)
  end

  defp filter?(%{"type" => "level", "in" => l}, r), do: r.level in l
  defp filter?(%{"type" => "client", "in" => l}, r), do: r.client in l
  defp filter?(%{"type" => "release", "in" => l}, r), do: r.release in l
  defp filter?(%{"type" => "tag", "key" => k, "value" => v}, r), do: r.tags[k] == v
  defp filter?(%{"type" => "handled", "value" => v}, r), do: r.handled == v
  defp filter?(_f, _r), do: false

  # the conditions that held; `[]` when the rule does not fire
  defp reasons(rule, st, prio) do
    held = for c <- rule.conditions, condition?(c, st, prio), do: c["type"]

    cond do
      held == [] -> []
      rule.match == "all" and length(held) < length(rule.conditions) -> []
      true -> Enum.uniq(held)
    end
  end

  defp condition?(%{"type" => "new_issue"}, st, _p), do: st.new?
  defp condition?(%{"type" => "regression"}, st, _p), do: st.regressed?
  defp condition?(%{"type" => "priority_at_least", "priority" => n}, _st, p), do: p >= n

  defp condition?(%{"type" => "frequency", "count" => n, "window_s" => w}, st, _p),
    do: Map.get(st.stats[:windows] || %{}, {"count", w}, 0) >= n

  defp condition?(%{"type" => "users", "count" => n, "window_s" => w}, st, _p),
    do: Map.get(st.stats[:windows] || %{}, {"users", w}, 0) >= n

  # shortcut: the baseline is the issue's average hour over the last 7 days (week - hour) / 167; a per-hour history
  # (issue_stats_hourly) would allow a seasonal baseline
  defp condition?(%{"type" => "issue_escalating"}, %{stats: %{hour: h, week: w}}, _p),
    do: h >= 5 and h >= 3 * ((w - h) / 167)

  defp condition?(_c, _st, _p), do: false

  defp fire(cfg, rule, issue, st, r, prio, reasons) do
    if fresh?({rule.id, issue.id}, rule.interval) do
      :telemetry.execute([:ket, :crashes, :alerts, :fired], %{count: 1}, %{
        env_id: cfg.env_id,
        rule_id: rule.id
      })

      base = args(cfg, rule, issue, st, r, prio, reasons)

      results =
        for {a, i} <- Enum.with_index(rule.actions),
            not (rule.digest != nil and a["type"] == "email") do
          base
          |> Map.put("action", i)
          |> with_content(a, r)
          |> Notify.new(unique: [period: rule.interval, keys: [:rule_id, :issue_id, :action]])
          |> insert()
        end

      # a failed insert must not throttle the retry for a whole interval
      if Enum.any?(results, &(&1 != :ok)), do: unfire({rule.id, issue.id})
      incident(cfg, rule, base)
    end
  end

  # 12 §4.1: the alert is also an incident (source crash_rule, one open per issue) in the shared incident list
  defp incident(cfg, rule, args) do
    Ket.AlertRules.open_external(%{
      source: "crash_rule",
      rule_id: rule.id,
      org_id: cfg.org_id,
      project_id: cfg.project_id,
      env_id: cfg.env_id,
      dedup_key: args["issue_id"],
      severity: priority_severity(args["priority"]),
      title: "#{args["short_id"]} #{args["title"]}",
      summary: Enum.join(args["reasons"] || [], ", "),
      labels: %{"issue" => args["issue_id"], "rule" => rule.name}
    })
  rescue
    e -> Logger.warning("crash alerts: incident not recorded: #{Exception.message(e)}")
  end

  defp priority_severity(5), do: "critical"
  defp priority_severity(4), do: "error"
  defp priority_severity(3), do: "warning"
  defp priority_severity(_), do: "info"

  # only an attaching Discord action carries the crash text: Oban args outlive erasure and retention
  defp with_content(args, %{"type" => "discord"} = a, r) do
    if a["attach"] == false,
      do: args,
      else:
        Map.put(
          args,
          "content",
          Normalize.cut(Report.full_content(r.event, r.client), @max_content)
        )
  end

  defp with_content(args, _a, _r), do: args

  defp unfire(key) do
    :ets.delete(@fired, key)
  rescue
    ArgumentError -> true
  end

  defp args(cfg, rule, issue, st, r, prio, reasons),
    do: %{
      "env_id" => cfg.env_id,
      "rule_id" => rule.id,
      "issue_id" => issue.id,
      "event" => "trigger",
      "short_id" => Report.short_id(cfg.slug, issue),
      "title" => issue.title,
      "culprit" => issue.culprit,
      "level" => r.level,
      "priority" => prio,
      "release" => r.release,
      "client" => r.client,
      "crash_id" => r.crash_id,
      "reasons" => reasons,
      "occurrences_24h" => st.stats[:day] || 0,
      "users_24h" => st.stats[:users_day] || 0,
      "link" => cfg.link && cfg.link <> issue.id
    }

  defp insert(job) do
    case Oban.insert(job) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("crash alerts: notify job not inserted: #{inspect(e)}")
        :error
    end
  rescue
    e ->
      Logger.warning("crash alerts: notify job not inserted: #{Exception.message(e)}")
      :error
  end

  # the per-node throttle in front of Oban's uniqueness: a hot issue does not insert-attempt on every flush
  defp fresh?(key, interval_s) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@fired, key) do
      [{_, until}] when until > now ->
        false

      _ ->
        :ets.insert(@fired, {key, now + interval_s * 1000})
        true
    end
  rescue
    ArgumentError -> true
  end

  # -- resolve and test

  @doc """
  Sends `resolve` events for `issue` through every PagerDuty and integration action of the env's enabled rules (12
  §4.1: only alert sinks act on them) and resolves the issue's crash incidents.
  """
  @spec resolved(String.t(), Issue.t()) :: :ok
  def resolved(env_id, issue) do
    case AlertRules.get(env_id) do
      %{rules: rules, slug: slug} = cfg ->
        resolve_incident(cfg, issue)

        # integration actions get the resolve too: alert sinks resolve natively, other channels skip it
        for rule <- rules,
            {%{"type" => t}, i} <- Enum.with_index(rule.actions),
            t in ["pagerduty", "integration"] do
          insert(
            Notify.new(%{
              "env_id" => env_id,
              "rule_id" => rule.id,
              "issue_id" => issue.id,
              "event" => "resolve",
              "action" => i,
              "short_id" => Report.short_id(slug, issue),
              "title" => issue.title
            })
          )
        end

        :ok

      nil ->
        :ok
    end
  end

  defp resolve_incident(cfg, issue) do
    Ket.AlertRules.resolve_external(cfg.org_id, "crash_rule", issue.id)
  rescue
    e -> Logger.warning("crash alerts: incident not resolved: #{Exception.message(e)}")
  end

  @doc """
  Sends a sample alert through each action of `rule` (an `AlertRule`) now, in `target` (`%{env_id, project_id}`):
  `[%{action, type, ok, error}]`.
  """
  @spec test(map(), map(), String.t()) :: [map()]
  def test(target, rule, slug) do
    args = %{
      "env_id" => target.env_id,
      "rule_id" => rule.id,
      "issue_id" => "iss_0000000000000000000000000",
      "event" => "trigger",
      "short_id" => String.upcase(slug) <> "-0",
      "title" => "Test alert from Ket",
      "culprit" => "crash_alert_rules.test",
      "level" => "error",
      "priority" => 3,
      "release" => "",
      "client" => nil,
      "reasons" => ["test"],
      "occurrences_24h" => 0,
      "users_24h" => 0,
      "content" => "TestError: a sample alert sent by crash_alert_rules.test\n"
    }

    for {a, i} <- Enum.with_index(rule.actions) do
      result =
        Notify.deliver(a, target.project_id, target.env_id, Notify.message(args, rule.name, a))

      case result do
        :ok -> %{action: i, type: a["type"], ok: true, error: nil}
        {:error, m} -> %{action: i, type: a["type"], ok: false, error: m}
      end
    end
  end
end
