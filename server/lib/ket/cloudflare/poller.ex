defmodule Ket.Cloudflare.Poller do
  @moduledoc """
  Worker metrics from Cloudflare's GraphQL Analytics API (28 §15), queue `integrations`. A cron job each minute
  (`cron/0`) queues one unique job per enabled `cloudflare` install that tracks something, retires what no install
  tracks any more and deletes what was retired long enough. An install's job runs its due streams in priority order,
  then a little backfill:

  | Stream | What | Every | Priority |
  |---|---|---|---|
  | `workers` | requests, errors, subrequests, CPU and wall time per tracked worker and minute | `metrics_every_s` (300 s) | 1 |
  | `scripts` | `GET /accounts/{id}/workers/scripts`: which workers exist, and the monitor states | `KET_CLOUDFLARE_SCRIPTS_EVERY_S` (900 s) | 2 |
  | `zones` | end-user requests per status class of the `traffic_zones` | `metrics_every_s` | 3 |
  | `security` | the zones' firewall events stored from Logpush (no Cloudflare call) | `metrics_every_s` | 4 |
  | `crons` | missed runs of Cron Triggers, from the stored runs (no Cloudflare call, `Ket.Cloudflare.Crons`) | 60 s | 5 |
  | `queues` | backlog and retries of the queues tracked workers consume (`Ket.Cloudflare.Queues`) | `metrics_every_s` | 6 |
  | `usage` | the month's requests, CPU time and cost per account (`Ket.Cloudflare.Usage`) | `KET_CLOUDFLARE_USAGE_EVERY_S` (3600 s) | 7 |

  The `scripts` stream also reads the deployments (`Ket.Cloudflare.Deploys`) and schedules of each worker that changed,
  or that was not read for 6 hours, and the accounts' queues.

  - **Windows**: Cloudflare's newest minutes lag, so a read ends 2 minutes ago and starts 10 minutes before the last
    one; changed minutes replace the stored points (`Ket.Cloudflare.Mapping`). After a pause it catches up in one-hour
    reads, at most `KET_CLOUDFLARE_METRICS_CATCHUP_H` back. A full answer (10,000 rows) is read again in halves.
  - **Budget**: Cloudflare allows a user 300 GraphQL queries per 5 minutes. The streams use at most `budget_share` of
    it (default 30 %); beyond that the lowest priority stream slows down first (`Ket.Railway.Budget.plan/3`). When
    Cloudflare still refuses, the install waits for the next window. shortcut: the share is per install, so two
    installs with tokens of one user share one Cloudflare limit; count per user once that is common.
  - **Backfill** (`backfill/4`): hourly rows, one day per step, from the oldest day up to the first live minute,
    through the late-data path, so the 1 h and 1 d rollups fill.

  The state lives in the install's cursor under `metrics`; other parts of the integration keep their own keys there.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: 55, fields: [:worker, :args], states: [:available, :scheduled, :executing]]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Api, Client, Crons, DeliveryWatch, Deploys, Destination, Events, Mapping}

  alias Ket.Cloudflare.{
    LogpushJob,
    Monitors,
    Observability,
    Queries,
    Queues,
    TokenCheck,
    Usage,
    WorkerExports,
    Workers
  }

  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Krm.{Ingest, Monitor}
  alias Ket.Railway.Budget
  alias Ket.Repo

  @minute 60_000
  @hour 3_600_000
  @day 86_400_000
  # https://developers.cloudflare.com/analytics/graphql-api/limits/ (per user and 5 minutes)
  @queries_per_5min 300
  @share 0.3
  @every_s 300
  @slack_ms 5_000
  @lag_ms 2 * @minute
  @overlap_ms 10 * @minute
  # Logpush delivers a batch up to 5 minutes after its first event, and retries for 5 more
  @log_overlap_ms Mapping.keep() * @minute
  @span_ms @hour
  @spans_per_run 4
  @scripts_per_query 100
  @retention_ms 31 * @day
  @max_chunks 8
  # a worker's deployments and schedules are read again after this long without a change
  @reread_ms 6 * @hour

  @doc "The `Oban.Cron` entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"install" => id}}) do
    case poll(id, System.system_time(:millisecond)) do
      {:ok, _} -> :ok
      {:error, %Error{} = e} -> {:error, e.message}
    end
  end

  def perform(%Oban.Job{}), do: dispatch(DateTime.utc_now())

  @doc """
  The cron's work: one poll job per install that tracks something, the monitors nothing tracks, and what changed in the
  deliveries (`Ket.Cloudflare.DeliveryWatch`).
  """
  @spec dispatch(DateTime.t()) :: :ok
  def dispatch(now) do
    installs = installs()
    for i <- installs, Workers.tracked(i) != [], do: enqueue(i.id)
    Monitors.retire_untracked(installs)
    Monitors.delete_retired(now)
    DeliveryWatch.run(now)
  end

  defp installs do
    Repo.all(
      from i in Integration,
        where: i.kind == "cloudflare" and i.enabled and is_nil(i.deleted_at)
    )
  end

  @doc """
  Has the `scripts` stream of every install that tracks one of `scripts` in `env_id` run now, and returns those that
  are tracked (`Ket.Cloudflare.Deploys.hint/2`).
  """
  @spec look(String.t(), [String.t()]) :: [String.t()]
  def look(env_id, scripts) do
    now = System.system_time(:millisecond)

    for i <- installs(),
        tracked =
          for(
            %{kind: "worker", env_id: ^env_id, script: s} <- Workers.tracked(i),
            s in scripts,
            do: s
          ),
        tracked != [],
        reduce: [] do
      acc ->
        save(i, fn st, _install -> Map.put(st, "look", now) end)
        enqueue(i.id)
        Enum.uniq(acc ++ tracked)
    end
  end

  @doc "Queues a poll of install `id` now. Never fails the caller."
  @spec enqueue(String.t()) :: :ok
  def enqueue(id) do
    %{"install" => id} |> new() |> Oban.insert()
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # --- the poll -----------------------------------------------------------------------------------------------------

  @doc """
  Runs install `id`'s due streams and backfill at `now` (ms) and saves its state. `opts`: `sink` (`fn env_id, entries
  -> :ok | {:error, e}`), `force` (every stream is due), `conn` and `database` (analytics, for `security`).
  `{:ok, %{ran: [stream], errors: %{stream => message}, stopped}}`; `stopped`: Cloudflare's limit ended the run.
  """
  @spec poll(String.t(), integer(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def poll(id, now, opts \\ []) do
    with %Integration{kind: "cloudflare", enabled: true, deleted_at: nil} = i <-
           Repo.get(Integration, id),
         {:ok, %{credentials: %{"token" => token}}} <- Integrations.resolved(i, i.env_id) do
      start = state(i)

      if (start["paused_until"] || 0) > now,
        do: {:ok, %{ran: [], errors: %{}, stopped: true}},
        else: {:ok, run(context(i, token, now, opts), start)}
    else
      {:error, %Error{}} = e -> e
      _ -> {:error, Error.new(:not_found, "no enabled cloudflare integration #{id}")}
    end
  end

  defp run(ctx, start) do
    {state, report} = run_streams(ctx, Map.delete(start, "paused_until"))
    state = if report.stopped, do: state, else: run_backfill(ctx, state, report)
    save(ctx.install, &merge(&1, &2, start, state))
    report
  end

  defp context(i, token, now, opts) do
    {workers, zones} = i |> Workers.tracked() |> Enum.split_with(&(&1.kind == "worker"))

    %{
      install: i,
      token: token,
      now: now,
      workers: workers,
      zones: zones,
      share: i.config["budget_share"] || @share,
      every_s: i.config["metrics_every_s"] || @every_s,
      queues: consumed(workers, state(i)),
      crons?: Enum.any?(workers, &(crons(state(i), &1) != [])),
      sink: Keyword.get(opts, :sink, &Ingest.append/2),
      force: Keyword.get(opts, :force, false),
      read: Keyword.take(opts, [:conn, :database])
    }
  end

  # `[{tracked worker, queue}]`, as the `scripts` stream last saw them
  defp consumed(workers, st) do
    for w <- workers,
        q <- get_in(st, ["queues", w.account]) || [],
        w.script in q["workers"],
        do: {w, q}
  end

  defp state(i), do: (i.cursor || %{})["metrics"] || %{}

  # --- streams ------------------------------------------------------------------------------------------------------

  # {[%{name, priority, every_s, queries, stretch}], throttled?}: only the streams with something to read
  defp plan(ctx) do
    specs =
      Enum.filter(
        [
          %{name: "workers", priority: 1, every_s: ctx.every_s, queries: worker_queries(ctx)},
          %{
            name: "scripts",
            priority: 2,
            every_s: Cloudflare.setting(:cloudflare_scripts_every_s),
            queries: 0
          },
          %{name: "zones", priority: 3, every_s: ctx.every_s, queries: length(ctx.zones)},
          %{name: "security", priority: 4, every_s: ctx.every_s, queries: 0},
          %{name: "crons", priority: 5, every_s: 60, queries: 0},
          %{name: "queues", priority: 6, every_s: ctx.every_s, queries: length(ctx.queues)},
          %{
            name: "usage",
            priority: 7,
            every_s: Cloudflare.setting(:cloudflare_usage_every_s),
            queries: ctx.workers |> Enum.uniq_by(& &1.account) |> length()
          }
        ],
        &applies?(ctx, &1.name)
      )

    {planned, throttled} =
      specs
      |> Enum.filter(&(&1.queries > 0))
      |> Enum.map(&%{&1 | every_s: &1.every_s / &1.queries})
      |> Budget.plan(@queries_per_5min * 12, ctx.share)

    stretch = Map.new(planned, &{&1.name, &1.stretch})
    {Enum.map(specs, &Map.put(&1, :stretch, stretch[&1.name] || 1)), throttled}
  end

  defp applies?(ctx, name) when name in ["zones", "security"], do: ctx.zones != []
  defp applies?(ctx, "queues"), do: ctx.queues != []
  defp applies?(ctx, "crons"), do: ctx.crons?
  defp applies?(ctx, _name), do: ctx.workers != []

  # counts and latency are two queries per account and 100 workers
  defp worker_queries(ctx) do
    ctx.workers
    |> Enum.group_by(& &1.account)
    |> Enum.map(fn {_, ws} -> 2 * ceil(length(ws) / @scripts_per_query) end)
    |> Enum.sum()
  end

  defp run_streams(ctx, state) do
    {specs, _throttled} = plan(ctx)
    report = %{ran: [], errors: %{}, stopped: false, queries: 0}

    Enum.reduce_while(specs, {state, report}, fn s, {st, rep} ->
      if due?(ctx, st, s), do: run_stream(ctx, s, st, rep), else: {:cont, {st, rep}}
    end)
  end

  defp run_stream(ctx, s, st, rep) do
    {st, error} = safe(fn -> stream(s.name, ctx, st) end, st)
    message = error && error.message
    rep = %{rep | queries: rep.queries + s.queries}

    rep =
      if error, do: put_in(rep.errors[s.name], message), else: %{rep | ran: rep.ran ++ [s.name]}

    if limited?(error) do
      wait = error.details[:retry_after] || 300
      st = st |> mark(s.name, nil, message) |> Map.put("paused_until", ctx.now + wait * 1000)
      {:halt, {st, %{rep | stopped: true}}}
    else
      {:cont, {mark(st, s.name, ctx.now, message), rep}}
    end
  end

  defp limited?(%Error{code: :rate_limited}), do: true
  defp limited?(_), do: false

  defp due?(%{force: true}, _st, _s), do: true

  defp due?(ctx, st, s) do
    case get_in(st, ["streams", s.name, "at"]) do
      # asked for since (`look/2`)
      at when is_integer(at) and s.name == "scripts" and is_map_key(st, "look") ->
        st["look"] > at or ctx.now - at >= s.every_s * 1000 - @slack_ms

      at when is_integer(at) ->
        ctx.now - at >= s.every_s * s.stretch * 1000 - @slack_ms

      _ ->
        true
    end
  end

  defp mark(st, name, at, error) do
    prev = get_in(st, ["streams", name]) || %{}
    entry = Map.put(prev, "error", error)
    entry = if at, do: Map.put(entry, "at", at), else: entry
    put_in(st, [Access.key("streams", %{}), name], entry)
  end

  defp safe(fun, st) do
    fun.()
  rescue
    e ->
      Logger.warning("Cloudflare poller: #{Exception.message(e)}")
      {st, Error.new(:internal, "The stream failed inside Ket; the server log has the reason.")}
  catch
    # a store that is down must not lose what the other streams did
    :exit, reason ->
      Logger.warning("Cloudflare poller: #{inspect(reason)}")

      {st,
       Error.new(
         :unavailable,
         "Ket's own storage did not answer; the stream runs again next time."
       )}
  end

  # every item runs even when one fails (one account's token rights say nothing about the next), but the limit ends it
  defp each(items, st, fun) do
    Enum.reduce_while(items, {st, nil}, fn item, {st, first} ->
      case fun.(item, st) do
        {:ok, st} -> {:cont, {st, first}}
        {:error, e, st} -> {if(limited?(e), do: :halt, else: :cont), {st, limit_or(e, first)}}
        {:error, e} -> {if(limited?(e), do: :halt, else: :cont), {st, limit_or(e, first)}}
      end
    end)
  end

  defp limit_or(e, first), do: if(limited?(e), do: e, else: first || e)

  defp stream("workers", ctx, st) do
    ctx.workers
    |> Enum.group_by(& &1.account)
    |> each(st, fn {account, workers}, st ->
      read(ctx, st, account, {@lag_ms, @overlap_ms}, fn span, st ->
        workers_span(ctx, st, account, workers, span)
      end)
    end)
  end

  defp stream("scripts", ctx, st) do
    ctx.workers
    |> Enum.group_by(& &1.account)
    |> each(st, fn {account, workers}, st -> scripts_of(ctx, st, account, workers) end)
  end

  defp stream("zones", ctx, st) do
    each(ctx.zones, st, fn zone, st ->
      with {:ok, st, zone} <- zone_info(ctx, st, zone),
           do:
             read(
               ctx,
               st,
               "zone:" <> zone.id,
               {@lag_ms, @overlap_ms},
               &zone_span(ctx, &2, zone, &1)
             )
    end)
  end

  defp stream("security", ctx, st) do
    ctx.zones
    |> Enum.group_by(& &1.env_id)
    |> each(st, fn {env_id, zones}, st ->
      # a zone is known once the zones stream read its name
      zones = for z <- zones, info = st["zones"][z.id], do: named(z, info)

      if zones == [],
        do: {:ok, st},
        else:
          read(
            ctx,
            st,
            "security:" <> env_id,
            {@minute, @log_overlap_ms},
            &security_span(ctx, &2, env_id, zones, &1)
          )
    end)
  end

  # the runs of the env's workers with Cron Triggers since the last check
  defp stream("crons", ctx, st) do
    grace = Cloudflare.setting(:cloudflare_cron_grace_s) * 1000

    ctx.workers
    |> Enum.filter(&(crons(st, &1) != []))
    |> Enum.group_by(& &1.env_id)
    |> each(st, fn {env_id, workers}, st ->
      from = workers |> Enum.map(&(st["crons"][&1.id] || %{})) |> Crons.from(ctx.now, grace)

      case Events.cron_runs(env_id, {from, ctx.now}, ctx.read) do
        {:ok, runs} ->
          by = Enum.group_by(runs, & &1.script)
          opts = %{now: ctx.now, grace_ms: grace}
          st = Enum.reduce(workers, st, &check_crons(&2, &1, by[&1.script] || [], opts))
          {:ok, states(st, ctx, workers)}

        {:error, _} ->
          {:error,
           Error.new(
             :unavailable,
             "Ket could not read the stored runs; it checks the schedules again in a minute."
           )}
      end
    end)
  end

  defp stream("queues", ctx, st) do
    to = floor_to(ctx.now - @lag_ms, @minute)
    span = {to - ctx.every_s * 1000, to}

    each(ctx.queues, st, fn {w, q}, st ->
      with {:ok, series} <- Queues.read(ctx.token, w, q, span), do: write(ctx, st, [{w, series}])
    end)
  end

  defp stream("usage", ctx, st) do
    for(%{kind: "account"} = a <- Workers.monitored(ctx.install), do: a)
    |> each(st, fn a, st ->
      known = get_in(st, ["usage", a.id])

      with {:ok, u} <- Usage.read(ctx.token, ctx.install.id, a.id, known, ctx.now),
           {:ok, st} <- write(ctx, st, [{a, Usage.series(a.id, u)}]),
           do: {:ok, put_in(st, [Access.key("usage", %{}), a.id], u)}
    end)
  end

  @doc "The month's usage of `install`'s accounts (or of `account_id`), asked for now: what `cloudflare_usage.get` shows."
  @spec usage(Integration.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def usage(install, account_id) do
    known = state(install)["usage"] || %{}
    now = System.system_time(:millisecond)

    with {:ok, api} <- Api.open(install),
         {:ok, accounts} <- usage_accounts(api, account_id),
         {:ok, views} <- usages(accounts, &Usage.read(api.token, install.id, &1, known[&1], now)) do
      p = Usage.pricing()
      pricing = %{plan: p["plan"], currency: p["currency"], read_on: p["read_on"]}

      {:ok,
       %{
         accounts: Enum.reverse(views),
         approximate: true,
         pricing: Map.put(pricing, :source, p["source"])
       }}
    end
  end

  defp usages(accounts, read) do
    Enum.reduce_while(accounts, {:ok, []}, fn a, {:ok, acc} ->
      case read.(a) do
        {:ok, u} -> {:cont, {:ok, [Usage.view(a, u) | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp usage_accounts(api, nil), do: {:ok, api.accounts}
  defp usage_accounts(api, id), do: with({:ok, id} <- Api.account(api, id), do: {:ok, [id]})

  @doc "The Cron Triggers of the tracked workers of `env_id`, from their monitors."
  @spec crons(String.t()) :: [map()]
  def crons(env_id) do
    for {{"worker", account, script}, %{state: state} = m} when state != "retired" <-
          Monitors.index(env_id),
        c <- m.platform_ref["crons"] || [],
        do: Map.merge(cron_view(c), %{script: script, account_id: account, monitor_id: m.id})
  end

  defp crons(st, w), do: get_in(st, ["workers", w.id, "crons"]) || []

  defp check_crons(st, w, runs, opts) do
    opts = Map.put(opts, :whole, whole(st, w))
    new = Crons.check(get_in(st, ["crons", w.id]), crons(st, w), runs, opts)
    put_in(st, [Access.key("crons", %{}), w.id], new)
  end

  # the sources that bring every run of the worker: nothing samples them, at Cloudflare or in Ket
  defp whole(st, w) do
    below =
      Repo.all(
        from d in Destination,
          where: d.env_id == ^w.env_id and d.sample_ratio < 1.0,
          distinct: true,
          select: d.mode
      )

    logpush =
      from j in LogpushJob,
        where: j.env_id == ^w.env_id and j.dataset == "workers_trace_events" and j.enabled,
        where: j.sample_rate < 1.0 or (not is_nil(j.filter) and j.filter != "")

    sampled = %{
      "cloudflare" =>
        get_in(st, ["workers", w.id, "sampled"]) == true or Enum.any?(below, &(&1 != :tail)),
      "cloudflare:tail" => :tail in below,
      "cloudflare:logpush" => Repo.exists?(logpush)
    }

    for {source, false} <- sampled, do: source
  end

  defp scripts_of(ctx, st, account, workers) do
    path = ["accounts", account, "workers", "scripts"]

    with {:ok, rows, _} <-
           Client.request(ctx.token, "GET", path, permission: permission(:scripts_read)) do
      found = for %{"id" => name} = row <- List.wrap(rows), into: %{}, do: {name, row}
      st = Enum.reduce(workers, st, &present(&2, &1, found, ctx.now))

      {st, error} =
        for(w <- workers, row = found[w.script], stale?(ctx, st, w, row), do: {w, row})
        |> each(st, fn {w, row}, st -> details(ctx, st, w, row) end)

      {st, error} = queues_of(st, ctx, account, error)
      st = states(st, ctx, workers)
      if error, do: {:error, error, st}, else: {:ok, st}
    end
  end

  # its deployments or schedules may have changed since they were read
  defp stale?(ctx, st, w, row) do
    case get_in(st, ["workers", w.id, "read"]) do
      [at, modified_on] -> modified_on != row["modified_on"] or ctx.now - at >= @reread_ms
      _ -> true
    end
  end

  defp details(ctx, st, w, row) do
    path = ["accounts", w.account, "workers", "scripts", w.script]
    opts = [permission: permission(:scripts_read)]

    with {:ok, deployments, _} <- Client.request(ctx.token, "GET", path ++ ["deployments"], opts),
         {:ok, schedules, _} <- Client.request(ctx.token, "GET", path ++ ["schedules"], opts) do
      known = st["workers"][w.id]
      # without an answer it is the one known
      d = Deploys.active(deployments) || %{id: known["deployment"], version: known["version"]}
      if known["deployment"] not in [nil, d.id], do: deployed(ctx, w, d, known["version"])

      entry =
        Map.merge(known, %{
          "read" => [ctx.now, row["modified_on"]],
          "deployment" => d.id,
          "version" => d.version || known["version"],
          "crons" => for(%{"cron" => c} <- List.wrap((schedules || %{})["schedules"]), do: c),
          "sampled" => sampled_export?(row["observability"])
        })

      {:ok, put_in(st, ["workers", w.id], entry)}
    end
  end

  defp deployed(ctx, w, deployment, previous) do
    Deploys.changed(ctx.install, w, deployment, previous)

    WorkerExports.recheck(%{
      token: ctx.token,
      install_id: ctx.install.id,
      accounts: ctx.install.config["account_ids"] || []
    })
  end

  # every signal the worker exports is sampled at Cloudflare, so a run may be missing for that reason alone
  defp sampled_export?(block) do
    block = Observability.normal(block)

    rates =
      for s <- Observability.signals(),
          %{"enabled" => true, "destinations" => [_ | _]} = section <- [block[s]],
          do: section["head_sampling_rate"] || 1

    rates != [] and Enum.all?(rates, &(&1 < 1))
  end

  # a token without the permission, or an account without Queues, has no queue series; the stream says why
  defp queues_of(st, ctx, account, error) do
    with false <- limited?(error),
         {:ok, queues} <- Queues.list(ctx.token, account) do
      st = put_in(st, [Access.key("queues", %{}), account], queues)
      {mark(st, "queues", nil, nil), error}
    else
      true -> {st, error}
      {:error, e} -> {mark(st, "queues", nil, e.message), if(limited?(e), do: e, else: error)}
    end
  end

  defp zone_span(ctx, st, zone, span) do
    key = "zone:" <> zone.id
    vars = %{"zone" => zone.id, "source" => "eyeball"}

    with {:ok, rows} <- rows(ctx, :zone_requests, vars, span) do
      {series, acc} = Mapping.zone(st["acc"][key], zone, span, rows)
      write(ctx, put_acc(st, key, acc), [{zone, series}])
    end
  end

  defp security_span(ctx, st, env_id, zones, span) do
    case Events.security(env_id, span, ctx.read) do
      {:ok, rows} ->
        by_zone = Enum.group_by(rows, & &1.zone)

        {pairs, st} =
          Enum.map_reduce(zones, st, fn zone, st ->
            key = "security:" <> zone.id
            events = by_zone[zone.name] || []
            {series, acc} = Mapping.security(st["acc"][key], zone, span, events)
            {{zone, series}, put_acc(st, key, acc)}
          end)

        write(ctx, st, pairs)

      error ->
        error
    end
  end

  # --- windows and queries ------------------------------------------------------------------------------------------

  # reads from the watermark of `key` to `lag` ago in spans of an hour, moving the watermark after each stored span
  defp read(ctx, st, key, {lag, overlap}, fun, left \\ @spans_per_run) do
    to = floor_to(ctx.now - lag, @minute)
    oldest = ctx.now - Cloudflare.setting(:cloudflare_metrics_catchup_h) * @hour
    from = (get_in(st, ["wm", key]) || to) - overlap
    from = from |> max(oldest) |> floor_to(@minute)
    stop = min(from + @span_ms, to)

    with true <- from < to,
         {:ok, next} <- fun.({from, stop}, st) do
      next = put_in(next, [Access.key("wm", %{}), key], stop)

      if stop < to and left > 1,
        do: read(ctx, next, key, {lag, overlap}, fun, left - 1),
        else: {:ok, next}
    else
      false -> {:ok, st}
      {:error, e} -> {:error, e, st}
    end
  end

  defp workers_span(ctx, st, account, workers, span) do
    with {:ok, counts, latency} <- worker_rows(ctx, account, workers, span, "") do
      {pairs, st} =
        Enum.map_reduce(workers, st, fn w, st ->
          worker_span(st, w, span, {counts[w.script] || [], latency[w.script] || []})
        end)

      with {:ok, st} <- write(ctx, st, pairs), do: {:ok, states(st, ctx, workers)}
    end
  end

  defp worker_span(st, w, {from, stop} = span, {counts, _latency} = rows) do
    key = "worker:" <> w.id
    {series, acc} = Mapping.worker(st["acc"][key], w, span, rows, {@minute, Mapping.keep()})
    st = put_acc(st, key, acc)
    st = if counts == [], do: st, else: seen(st, w, stop)
    # where live points begin: a backfill ends there
    {{w, series}, Map.put(st, "live", Map.put_new(st["live"] || %{}, w.id, from))}
  end

  # counts and latency rows by script name
  defp worker_rows(ctx, account, workers, span, suffix) do
    workers
    |> Enum.chunk_every(@scripts_per_query)
    |> Enum.reduce_while({:ok, [], []}, fn chunk, {:ok, counts, latency} ->
      vars = %{"account" => account, "scripts" => Enum.map(chunk, & &1.script)}

      with {:ok, c} <- rows(ctx, query("workers", suffix), vars, span),
           {:ok, l} <- rows(ctx, query("latency", suffix), vars, span) do
        {:cont, {:ok, c ++ counts, l ++ latency}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, counts, latency} -> {:ok, by_script(counts), by_script(latency)}
      error -> error
    end
  end

  defp query("workers", ""), do: :workers
  defp query("latency", ""), do: :latency
  defp query("workers", "hourly"), do: :workers_hourly
  defp query("latency", "hourly"), do: :latency_hourly

  defp by_script(rows), do: Enum.group_by(rows, &get_in(&1, ["dimensions", "scriptName"]))

  # one query's rows; a full answer may be cut, so its window is read again in halves
  defp rows(ctx, query, vars, {from, to}) do
    vars = Map.merge(vars, %{"since" => iso(from), "until" => iso(to)})

    with {:ok, data, _} <-
           Client.graphql(ctx.token, Queries.text(query), vars,
             permission: permission(:analytics_read)
           ) do
      rows = answer(data["viewer"])
      half = floor_to(div(from + to, 2), @minute)

      if length(rows) >= Queries.limit() and half > from,
        do: halves(ctx, query, vars, {from, half, to}),
        else: {:ok, rows}
    end
  end

  defp halves(ctx, query, vars, {from, half, to}) do
    with {:ok, a} <- rows(ctx, query, vars, {from, half}),
         {:ok, b} <- rows(ctx, query, vars, {half, to}),
         do: {:ok, a ++ b}
  end

  defp permission(feature), do: Map.fetch!(TokenCheck.permissions(), feature)

  defp answer(%{"accounts" => [%{"workersInvocationsAdaptive" => rows} | _]}) when is_list(rows),
    do: rows

  defp answer(%{"zones" => [%{"httpRequestsAdaptiveGroups" => rows} | _]}) when is_list(rows),
    do: rows

  defp answer(_), do: []

  # --- workers and zones --------------------------------------------------------------------------------------------

  defp present(st, w, found, now) do
    row = found[w.script]
    known = get_in(st, ["workers", w.id]) || %{}

    # a worker that was never seen counts from now: it retires a day later, not at once
    entry =
      if row,
        do:
          Map.merge(known, %{
            "present" => true,
            "seen" => now,
            "modified_on" => row["modified_on"]
          }),
        else: Map.merge(known, %{"present" => false, "seen" => known["seen"] || now})

    put_in(st, [Access.key("workers", %{}), w.id], entry)
  end

  # requests prove a worker the script list does not have (yet)
  defp seen(st, w, at) do
    known = get_in(st, ["workers", w.id]) || %{}
    entry = Map.put(known, "seen", max(at, known["seen"] || 0))
    put_in(st, [Access.key("workers", %{}), w.id], entry)
  end

  # every worker's monitor follows what is known of it now
  defp states(st, ctx, workers) do
    for {env_id, ws} <- Enum.group_by(workers, & &1.env_id),
        index = Monitors.index(env_id),
        w <- ws do
      known = get_in(st, ["workers", w.id]) || %{}

      # a worker nobody ever saw gets no monitor
      if known["present"] == true or map_size(st["acc"]["worker:" <> w.id] || %{}) > 0 or
           is_map_key(index, {"worker", w.account, w.script}) do
        follow(ctx, st, index, w, known)
      end
    end

    st
  end

  defp follow(ctx, st, index, w, known) do
    with {:ok, m} <- Monitors.ensure(index, w, ctx.install) do
      ref = for k <- ~w(modified_on version), v = known[k], into: %{}, do: {k, v}
      crons = cron_views(st, w)
      # one that lost its last trigger shows none
      ref = if crons != [] or m.platform_ref["crons"], do: Map.put(ref, "crons", crons), else: ref
      m = Monitors.put_ref(m, ref)

      facts = %{
        # of the triggers it still has
        late: (st["crons"][w.id] || %{}) |> Map.take(crons(st, w)) |> Crons.late(),
        present: known["present"],
        seen_ms: known["seen"],
        ratio: ratio(st, w),
        limit: w.error_ratio
      }

      Monitors.follow(m, facts, ctx.now)
    end
  end

  defp cron_views(st, w) do
    case crons(st, w) do
      [] -> []
      crons -> Crons.view(crons, get_in(st, ["crons", w.id]), %{whole: whole(st, w)})
    end
  end

  defp ratio(st, w) do
    if wm = get_in(st, ["wm", w.account]),
      do: Mapping.error_ratio(st["acc"]["worker:" <> w.id], div(wm, @minute))
  end

  defp zone_info(ctx, st, zone) do
    case st["zones"][zone.id] do
      %{} = info ->
        {:ok, st, named(zone, info)}

      nil ->
        case Client.request(ctx.token, "GET", ["zones", zone.id],
               permission: "Zone · Zone · Read"
             ) do
          {:ok, %{"name" => name} = z, _} ->
            info = %{"name" => name, "account_id" => get_in(z, ["account", "id"]) || ""}
            {:ok, put_in(st, [Access.key("zones", %{}), zone.id], info), named(zone, info)}

          {:ok, _, _} ->
            {:error, Error.new(:upstream_error, "Cloudflare answered no zone #{zone.id}."), st}

          {:error, e} ->
            {:error, e, st}
        end
    end
  end

  defp named(zone, info),
    do: Map.merge(zone, %{name: info["name"], account: info["account_id"]})

  defp put_acc(st, key, acc), do: put_in(st, [Access.key("acc", %{}), key], acc)

  # --- writes -------------------------------------------------------------------------------------------------------

  # `[{tracked item, series}]` → monitors → the krm WAL records; old points re-roll their hours and days
  defp write(ctx, st, pairs) do
    pairs = Enum.reject(pairs, fn {_, series} -> series == [] end)

    pairs
    |> Enum.group_by(fn {item, _} -> item.env_id end)
    |> Enum.reduce_while({:ok, st}, fn {env_id, pairs}, ok ->
      case write_env(ctx, env_id, pairs) do
        :ok -> {:cont, ok}
        error -> {:halt, error}
      end
    end)
  end

  defp write_env(ctx, env_id, pairs) do
    index = Monitors.index(env_id)

    Enum.reduce_while(pairs, :ok, fn {item, series}, :ok ->
      case Monitors.ensure(index, item, ctx.install) do
        # a disabled monitor's data is refused, as from an agent
        {:ok, %Monitor{enabled: false}} -> {:cont, :ok}
        {:ok, m} -> store(ctx, item, running(m, item), series)
        {:error, e} -> {:halt, {:error, error(e)}}
      end
    end)
  end

  # a worker's state has its own rules (`states/3`)
  defp running(m, %{kind: "worker"}), do: m

  defp running(m, _zone_or_account) do
    {:ok, m} = Ket.Krm.set_state(m, "online", "cloudflare: running")
    m
  end

  defp store(ctx, item, m, series) do
    {entries, stats} = Ingest.samples(m, items(m, series), ctx.now)

    case ctx.sink.(item.env_id, entries) do
      :ok ->
        Ingest.late(m, stats, ctx.now)
        {:cont, :ok}

      {:error, e} ->
        {:halt, {:error, error(e)}}
    end
  end

  defp items(m, series) do
    hashes =
      series
      |> Enum.map(&{&1.name, Enum.to_list(Map.put(&1.labels, "monitor", m.name))})
      |> Ket.Wire.krm_series_hashes()

    for {s, hash} <- Enum.zip(series, hashes), {ts, v} <- s.points do
      {%{name: s.name, kind: s.kind, unit: s.unit, labels: s.labels, hash: hash},
       {ts, v, nil, nil, nil, nil}}
    end
  end

  defp error(%Error{} = e), do: e

  defp error(e) do
    Logger.warning("Cloudflare poller: #{inspect(e)}")

    Error.new(
      :unavailable,
      "Ket could not store the metrics; it reads them again on the next run."
    )
  end

  # --- backfill -----------------------------------------------------------------------------------------------------

  @doc """
  Queues the history of `ids` (tracked workers) from `days` (1..31) before `now` (ms) up to their first live minute;
  a running backfill of a worker starts over.
  """
  @spec backfill(Integration.t(), [String.t()], pos_integer(), integer()) :: Integration.t()
  def backfill(i, ids, days, now) do
    from = floor_to(now - days * @day, @hour)
    entry = %{"from" => from, "next" => from, "days" => days}

    save(i, fn st, _install ->
      Map.put(st, "backfill", Map.merge(st["backfill"] || %{}, Map.new(ids, &{&1, entry})))
    end)
  end

  @doc "Drops everything kept of workers `ids` (untracked, or moved to another env)."
  @spec forget(Integration.t(), [String.t()]) :: Integration.t()
  def forget(i, ids) do
    save(i, fn st, _install -> drop(st, ids) end)
  end

  defp drop(st, ids) do
    st = Map.replace(st, "acc", Map.drop(st["acc"] || %{}, Enum.map(ids, &("worker:" <> &1))))

    Enum.reduce(~w(live workers backfill crons), st, fn key, st ->
      Map.replace(st, key, Map.drop(st[key] || %{}, ids))
    end)
  end

  defp run_backfill(ctx, st, report) do
    per_minute = @queries_per_5min / 5 * ctx.share
    chunks = trunc((per_minute - report.queries) / 2) |> max(0) |> min(@max_chunks)

    Enum.reduce_while(List.duplicate(nil, chunks), st, fn _, st ->
      with %{} = w <- Enum.find(ctx.workers, &pending?(st, &1)),
           {:ok, st} <- safe_chunk(ctx, st, w) do
        {:cont, st}
      else
        nil -> {:halt, st}
        {:error, e} -> {:halt, backfill_failed(ctx, st, e)}
      end
    end)
  end

  # a worker's history ends where its live points begin, so it waits for the first live read
  defp pending?(st, w) do
    b = get_in(st, ["backfill", w.id])
    live = get_in(st, ["live", w.id])
    b != nil and live != nil and b["next"] < live
  end

  defp safe_chunk(ctx, st, w) do
    chunk(ctx, st, w)
  rescue
    e ->
      Logger.warning("Cloudflare backfill: #{Exception.message(e)}")

      {:error,
       Error.new(:internal, "The backfill failed inside Ket; the server log has the reason.")}
  catch
    :exit, reason ->
      Logger.warning("Cloudflare backfill: #{inspect(reason)}")
      {:error, Error.new(:unavailable, "Ket's own storage did not answer; the backfill goes on.")}
  end

  defp backfill_failed(ctx, st, e) do
    st = mark(st, "backfill", ctx.now, e.message)

    if limited?(e),
      do: Map.put(st, "paused_until", ctx.now + (e.details[:retry_after] || 300) * 1000),
      else: st
  end

  defp chunk(ctx, st, w) do
    b = st["backfill"][w.id]
    # what Cloudflare still keeps; an hour may have passed since the backfill was asked for
    from = max(b["next"], floor_to(ctx.now - @retention_ms, @hour) + @hour)
    live = st["live"][w.id]
    stop = min(from + @day, live)

    if from >= stop,
      do: {:ok, put_in(st, ["backfill", w.id, "next"], live)},
      else: read_chunk(ctx, st, w, b, {from, stop})
  end

  defp read_chunk(ctx, st, w, b, {_from, stop} = span) do
    with {:ok, counts, latency} <- worker_rows(ctx, w.account, [w], span, "hourly"),
         rows = {counts[w.script] || [], latency[w.script] || []},
         {series, acc} = Mapping.worker(b["acc"], w, span, rows, {@hour, 0}),
         {:ok, st} <- write(ctx, st, [{w, series}]) do
      st = mark(st, "backfill", ctx.now, nil)
      {:ok, put_in(st, ["backfill", w.id], Map.merge(b, %{"next" => stop, "acc" => acc}))}
    end
  end

  # --- state --------------------------------------------------------------------------------------------------------

  # read-modify-write of the stored state, so a track, untrack or backfill during a poll is not lost
  defp save(%Integration{} = i, fun) do
    {:ok, i} =
      Integrations.with_lock(i, fn fresh ->
        cursor = Map.put(fresh.cursor || %{}, "metrics", fun.(state(fresh), fresh))
        {:ok, fresh |> Ecto.Changeset.change(cursor: cursor) |> Repo.update!()}
      end)

    i
  end

  # a poll's state `ours` over the `stored` one: what was forgotten or asked for since the poll's `start` wins
  defp merge(stored, install, start, ours) do
    tracked = for t <- Workers.tracked(install), into: MapSet.new(), do: {t.kind, t.id}
    ours = drop(ours, forgotten(stored, tracked, start, ours))

    acc =
      Map.reject(ours["acc"] || %{}, fn
        {"worker:" <> _, series} -> series == %{}
        {key, series} -> series == %{} or {"zone", zone_id(key)} not in tracked
      end)

    ours = if look = stored["look"], do: Map.put(ours, "look", look), else: ours
    ours |> Map.put("backfill", backfills(stored, tracked, start, ours)) |> Map.put("acc", acc)
  end

  # untracked, or moved to another env, since the poll began
  defp forgotten(stored, tracked, start, ours) do
    was = start["live"] || %{}
    is = stored["live"] || %{}

    for id <- Map.keys(ours["live"] || %{}),
        {"worker", id} not in tracked or (is_map_key(was, id) and not is_map_key(is, id)),
        do: id
  end

  # a backfill asked for since the poll began replaces the one it worked on; a finished one goes
  defp backfills(stored, tracked, start, ours) do
    get = fn st, id -> get_in(st, ["backfill", id]) end

    for {"worker", id} <- tracked,
        b = if(get.(stored, id) == get.(start, id), do: get.(ours, id), else: get.(stored, id)),
        not finished?(b, ours["live"][id]),
        into: %{},
        do: {id, b}
  end

  # one that waits for its first live minute is not
  defp finished?(_b, nil), do: false
  defp finished?(b, live), do: b["next"] >= live

  defp zone_id(key), do: key |> String.split(":", parts: 2) |> List.last()

  # --- the view (`cloudflare_metrics.streams`) ----------------------------------------------------------------------

  @doc "`cloudflare_metrics.streams` of install `i`: budget, streams, tracked workers and zones with their progress."
  @spec view(Integration.t()) :: map()
  def view(%Integration{} = i) do
    ctx = context(i, nil, System.system_time(:millisecond), [])
    st = state(i)
    {specs, throttled} = plan(ctx)
    planned = for s <- specs, do: s.queries * 300 / (s.every_s * s.stretch)

    %{
      throttled: throttled,
      paused_until: if((st["paused_until"] || 0) > ctx.now, do: iso(st["paused_until"])),
      budget: %{
        limit: @queries_per_5min,
        share: ctx.share,
        planned: planned |> Enum.sum() |> Kernel.*(1.0) |> Float.round(1)
      },
      streams: Enum.map(specs, &stream_view(&1, st)),
      # no stream while Cloudflare refuses the list of queues, so the reason is here
      queues_error: get_in(st, ["streams", "queues", "error"]),
      backfill_error: get_in(st, ["streams", "backfill", "error"]),
      workers: views(ctx.workers, st),
      zones: views(ctx.zones, st)
    }
  end

  @doc "One tracked worker (`<account id>/<script name>`) as `view/1` shows it."
  @spec worker_view(Integration.t(), String.t()) :: map()
  def worker_view(i, id) do
    [view] = i |> Workers.tracked() |> Enum.filter(&(&1.id == id)) |> views(state(i))
    view
  end

  defp stream_view(s, st) do
    last = get_in(st, ["streams", s.name]) || %{}

    %{
      name: s.name,
      every_s: s.every_s,
      stretch: s.stretch,
      queries: s.queries,
      last_run_at: iso(last["at"]),
      error: last["error"]
    }
  end

  defp views(items, st) do
    index = items |> Enum.map(& &1.env_id) |> Enum.uniq() |> Map.new(&{&1, Monitors.index(&1)})
    Enum.map(items, &item_view(&1, st, index[&1.env_id]))
  end

  defp item_view(%{kind: "zone"} = z, st, index) do
    info = st["zones"][z.id] || %{}

    Map.merge(monitor_view(index[{"zone", info["account_id"], z.id}]), %{
      zone_id: z.id,
      zone: info["name"],
      env_id: z.env_id,
      watermark: iso(get_in(st, ["wm", "zone:" <> z.id]))
    })
  end

  defp item_view(w, st, index) do
    known = get_in(st, ["workers", w.id]) || %{}

    Map.merge(monitor_view(index[{"worker", w.account, w.script}]), %{
      account_id: w.account,
      script: w.script,
      env_id: w.env_id,
      present: known["present"],
      last_seen_at: iso(known["seen"]),
      modified_on: known["modified_on"],
      version: known["version"],
      crons: Enum.map(cron_views(st, w), &cron_view/1),
      error_ratio: ratio(st, w),
      error_ratio_limit: w.error_ratio,
      watermark: iso(get_in(st, ["wm", w.account])),
      backfill: backfill_view(get_in(st, ["backfill", w.id]), get_in(st, ["live", w.id]))
    })
  end

  defp cron_view(c),
    do: %{
      cron: c["cron"],
      status: c["status"],
      last_run_at: iso(c["last_run_at"]),
      missed: Enum.map(c["missed"], &iso/1)
    }

  defp monitor_view(nil), do: %{monitor_id: nil, monitor: nil, state: nil}
  defp monitor_view(m), do: %{monitor_id: m.id, monitor: m.name, state: m.state}

  defp backfill_view(nil, _live), do: nil

  defp backfill_view(b, live) do
    whole = (live || b["from"] + b["days"] * @day) - b["from"]

    %{
      days: b["days"],
      from: iso(b["from"]),
      done_until: iso(b["next"]),
      progress: Float.round(min((b["next"] - b["from"]) / max(whole, 1), 1.0), 3)
    }
  end

  defp floor_to(ms, step), do: ms - rem(ms, step)
  defp iso(nil), do: nil

  defp iso(ms),
    do: ms |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
