defmodule Ket.Crashes.IssueWriter do
  @moduledoc """
  The per-node coalescing issue writer (06 §2.4 steps 4-5, edge role). `seen/1` (from `Ket.Crashes.Pipeline`) and
  `release_seen/3` (session items) are casts; every `flush_ms` (250 ms) one app-DB transaction per 500 issues:

    * creates the releases first seen (`Ket.Crashes.Releases.ensure/2`, project-level);
    * creates the new issues (`INSERT … ON CONFLICT DO NOTHING`: only the node whose insert wins reports the issue
      as created, so concurrent first occurrences on several nodes converge on one row), with a short number from
      `project_counters` (a row lock, not an advisory lock) and the first matching ownership rule's assignee;
    * updates the touched ones: `last_seen_at`, `times_seen` (+n), first/last release, the worst level, the priority
      (the max over the last 24 h, approximately: it restarts from the batch when the issue was not seen for a day);
    * reopens resolved issues whose new occurrences meet the regression criteria (`Ket.Crashes.IssueState`), with a
      `regression` activity.

  After the commit: `{:issue_created, env_id, issue_id}` and `{:issue_regressed, env_id, issue_id, release}` on PubSub
  topic `"iss:<env_id>"` (for alerts, #88) and `[:ket, :crashes, :issue, :created | :regressed]` telemetry; then the
  buffered `$crash` events go through `Ket.Ingest.ingest_internal/3`. A failed chunk is retried one issue per transaction;
  an issue that fails alone while other writes succeed is dropped on its third such flush (poison data), otherwise
  failed issues wait for the next flush (a DB outage loses nothing); past 20 000 pending issues new ones are dropped (counted in
  `[:ket, :crashes, :issue_writer, :dropped]`; their rows are in ClickHouse, the issue is created by its next
  occurrence). Then the flush's alert reports (`seen/1`'s `report`, at most 10 per issue and 256 per flush) go to
  `Ket.Crashes.Alerts.flushed/1` (the `crash.report` hook and the alert rules, #88).
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Crashes.{
    Alerts,
    Grouping,
    Issue,
    IssueActivity,
    IssueState,
    Pipeline,
    ProjectCounter,
    Releases
  }

  alias Ket.Repo

  @flush_ms 250
  @chunk 500
  @max_pending 20_000
  @max_events 10_000
  @max_reports 256
  @reserved_reports 256
  @max_issue_reports 10
  @max_releases 20
  @day_s 86_400
  @max_attempts 3

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Records one grouped occurrence (async; see `Ket.Crashes.Pipeline` for the fields)."
  @spec seen(map()) :: :ok
  def seen(touch), do: GenServer.cast(__MODULE__, {:seen, touch})

  @doc "Records that `env_id` saw release `version` at `at` (async; the release is created if new)."
  @spec release_seen(String.t(), String.t(), DateTime.t()) :: :ok
  def release_seen(env_id, version, at),
    do: GenServer.cast(__MODULE__, {:release, env_id, version, at})

  @doc "Flushes now (tests, shutdown); returns what the flush created and regressed."
  @spec flush(GenServer.server()) :: %{created: [String.t()], regressed: [String.t()]}
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush, 60_000)

  # `config :ket, Ket.Crashes.IssueWriter, flush_ms:` (`:infinity`: only `flush/1` writes, tests)
  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, default)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       issues: %{},
       releases: %{},
       events: %{},
       n_events: 0,
       reports: %{},
       n_reports: 0,
       timer: nil,
       flush_ms: Keyword.get(opts, :flush_ms, config(:flush_ms, @flush_ms))
     }, {:continue, :preload}}
  end

  # the storm guard counts ids new to this node: the issues seen in the last hour are not new
  @impl true
  def handle_continue(:preload, s) do
    since = DateTime.add(DateTime.utc_now(), -3600, :second)

    try do
      Pipeline.remember(
        Repo.all(from(i in Issue, where: i.last_seen_at > ^since, select: i.id, limit: 50_000))
      )
    rescue
      e -> Logger.warning("crash issue writer: preload failed: #{Exception.message(e)}")
    end

    {:noreply, s}
  end

  @impl true
  def handle_cast({:seen, t}, s) do
    t = %{t | ts: usec(t.ts)}

    s =
      cond do
        Map.has_key?(s.issues, t.issue_id) ->
          %{s | issues: Map.update!(s.issues, t.issue_id, &merge(&1, t))}

        map_size(s.issues) >= @max_pending ->
          :telemetry.execute([:ket, :crashes, :issue_writer, :dropped], %{count: 1}, %{})
          s

        true ->
          %{s | issues: Map.put(s.issues, t.issue_id, agg(t))}
      end

    s = if t.release != "", do: add_release(s, t.env_id, t.release, t.ts), else: s
    {:noreply, s |> add_event(t) |> add_report(t) |> schedule()}
  end

  def handle_cast({:release, env_id, version, at}, s),
    do: {:noreply, s |> add_release(env_id, version, usec(at)) |> schedule()}

  # timestamp(6) columns take microsecond precision only
  defp usec(%DateTime{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  @impl true
  def handle_call(:flush, _from, s) do
    {result, s} = run(s)
    {:reply, result, s}
  end

  @impl true
  def handle_info(:flush, s) do
    {_result, s} = run(%{s | timer: nil})
    {:noreply, schedule(s)}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    run(s)
    :ok
  end

  defp schedule(%{timer: nil, flush_ms: ms} = s) when is_integer(ms) do
    if map_size(s.issues) > 0 or map_size(s.releases) > 0 or s.n_events > 0,
      do: %{s | timer: Process.send_after(self(), :flush, ms)},
      else: s
  end

  defp schedule(s), do: s

  # -- aggregation

  defp agg(t),
    do: %{
      env_id: t.env_id,
      issue_id: t.issue_id,
      fingerprint: t.fingerprint,
      title: t.title,
      culprit: t.culprit,
      platform: t.platform,
      level: t.level,
      priority: t.priority,
      assignee: t.assignee,
      count: 1,
      first_ts: t.ts,
      first_release: t.release,
      last_ts: t.ts,
      last_release: t.release,
      releases: if(t.release == "", do: %{}, else: %{t.release => t.ts}),
      paths: Map.get(t, :paths, [])
    }

  defp merge(a, t) do
    a = %{
      a
      | count: a.count + 1,
        level: IssueState.worst(a.level, t.level),
        priority: max(a.priority, t.priority),
        releases: add_seen_release(a.releases, t.release, t.ts),
        paths: if(a.paths == [], do: Map.get(t, :paths, []), else: a.paths)
    }

    a =
      if DateTime.compare(t.ts, a.first_ts) == :lt,
        do: %{a | first_ts: t.ts, first_release: t.release},
        else: a

    if DateTime.compare(t.ts, a.last_ts) == :gt,
      do: %{a | last_ts: t.ts, last_release: t.release, title: t.title, culprit: t.culprit},
      else: a
  end

  defp add_seen_release(rs, "", _ts), do: rs

  defp add_seen_release(rs, rel, ts) do
    cond do
      Map.has_key?(rs, rel) -> Map.update!(rs, rel, &Enum.max([&1, ts], DateTime))
      map_size(rs) < @max_releases -> Map.put(rs, rel, ts)
      true -> rs
    end
  end

  defp add_release(s, env_id, version, at) do
    seen = Map.get(s.releases, env_id, %{})

    seen =
      cond do
        Map.has_key?(seen, version) -> Map.update!(seen, version, &Enum.min([&1, at], DateTime))
        map_size(seen) < 1000 -> Map.put(seen, version, at)
        true -> seen
      end

    %{s | releases: Map.put(s.releases, env_id, seen)}
  end

  defp add_event(%{n_events: n} = s, %{event: %{} = ev, env_id: env}) when n < @max_events,
    do: %{s | events: Map.update(s.events, env, [ev], &[ev | &1]), n_events: n + 1}

  defp add_event(s, _t), do: s

  # the alert reports (`Ket.Crashes.Alerts`): at most 10 per issue and 256 per flush (each holds its event); an
  # issue's first report may also use 256 reserved slots, so busy known issues cannot starve a new issue's alert
  defp add_report(%{n_reports: n} = s, %{report: %{} = r, issue_id: id}) do
    case Map.get(s.reports, id, []) do
      rs
      when (rs == [] and n < @max_reports + @reserved_reports) or
             (length(rs) < @max_issue_reports and n < @max_reports) ->
        %{s | reports: Map.put(s.reports, id, [r | rs]), n_reports: n + 1}

      _ ->
        :telemetry.execute([:ket, :crashes, :alerts, :report_dropped], %{count: 1}, %{
          issue_id: id
        })

        s
    end
  end

  defp add_report(s, _t), do: s

  # -- flushing

  defp run(s) do
    chunks = s.issues |> Map.values() |> Enum.chunk_every(@chunk)
    chunks = if chunks == [], do: [[]], else: chunks
    empty = %{created: [], regressed: [], ok?: false}

    {result, failed, rel} =
      Enum.reduce(chunks, {empty, [], s.releases}, fn chunk, {acc, failed, rel} ->
        case write(chunk, rel) do
          {:ok, r} ->
            {add(acc, r), failed, %{}}

          {:error, reason} ->
            Logger.warning(
              "crash issue writer: flush failed, retrying per issue: #{inspect(reason)}"
            )

            {acc, bad} = isolate(chunk, acc)
            {acc, failed ++ bad, rel}
        end
      end)

    rel = retry_releases(rel, result.ok?)

    # an issue that failed alone while other writes of this flush succeeded is poison (bad data, not a DB outage)
    failed = if result.ok?, do: Enum.flat_map(failed, &poison/1), else: failed

    events(s.events)
    # reports of issues still unwritten are dropped: the alert evaluator reads the issue row
    Alerts.flushed(%{
      created: result.created,
      regressed: result.regressed,
      reports: Map.drop(s.reports, Enum.map(failed, & &1.issue_id))
    })

    {Map.delete(result, :ok?),
     %{
       s
       | issues: Map.new(failed, &{&1.issue_id, &1}),
         releases: rel,
         events: %{},
         n_events: 0,
         reports: %{},
         n_reports: 0
     }}
  end

  defp add(acc, r),
    do: %{
      created: acc.created ++ r.created,
      regressed: acc.regressed ++ r.regressed,
      ok?: true
    }

  defp isolate(chunk, acc) do
    Enum.reduce(chunk, {acc, []}, fn a, {acc, bad} ->
      case write([a], %{}) do
        {:ok, r} -> {add(acc, r), bad}
        {:error, _} -> {acc, [a | bad]}
      end
    end)
  end

  defp retry_releases(rel, _ok?) when map_size(rel) == 0, do: rel

  defp retry_releases(rel, ok?) do
    case write([], rel) do
      {:ok, _} ->
        %{}

      {:error, reason} when ok? ->
        Logger.warning("crash issue writer: dropped first-seen releases: #{inspect(reason)}")

        :telemetry.execute(
          [:ket, :crashes, :issue_writer, :dropped],
          %{count: map_size(rel)},
          %{}
        )

        %{}

      {:error, _} ->
        rel
    end
  end

  defp poison(a) do
    case Map.get(a, :attempts, 0) + 1 do
      n when n >= @max_attempts ->
        Logger.warning("crash issue writer: dropped issue #{a.issue_id} after #{n} failed writes")
        :telemetry.execute([:ket, :crashes, :issue_writer, :dropped], %{count: 1}, %{})
        []

      n ->
        [Map.put(a, :attempts, n)]
    end
  end

  defp write([], rel) when map_size(rel) == 0, do: {:ok, %{created: [], regressed: []}}

  defp write(aggs, releases) do
    envs = Enum.uniq(Enum.map(aggs, & &1.env_id) ++ Map.keys(releases))

    tx =
      Repo.transact_write(fn ->
        projects = projects(envs)

        for {env, seen} <- releases,
            p = projects[env],
            do: Releases.ensure(p, seen, implicit: true)

        now = DateTime.utc_now()
        aggs = Enum.filter(aggs, &Map.has_key?(projects, &1.env_id))
        existing = existing(Enum.map(aggs, & &1.issue_id))
        {old, new} = Enum.split_with(aggs, &Map.has_key?(existing, &1.issue_id))
        {created, raced} = create(new, projects, now)
        existing = Map.merge(existing, existing(Enum.map(raced, & &1.issue_id)))
        regressed = for a <- old ++ raced, r = update(existing[a.issue_id], a, now), do: r
        {:ok, %{created: created, regressed: regressed}}
      end)

    with {:ok, r} <- tx do
      notify(r)

      {:ok,
       %{
         created: Enum.map(r.created, & &1.issue_id),
         regressed: Enum.map(r.regressed, &elem(&1, 1))
       }}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp projects(envs) do
    ids = for e <- envs, {:ok, _} <- [Ket.ID.decode(e, "env")], do: e

    ids
    |> Enum.flat_map(fn e ->
      case Ket.Tenancy.get_environment(e) do
        nil -> []
        env -> [{e, env.project_id}]
      end
    end)
    |> Map.new()
  end

  defp existing([]), do: %{}

  defp existing(ids) do
    q = from(i in Issue, where: i.id in ^ids)
    q = if Repo.dialect() == :postgres, do: Ecto.Query.lock(q, "FOR UPDATE"), else: q
    q |> Repo.all() |> Map.new(&{&1.id, &1})
  end

  # one insert per new issue: its count says whether this node created it (06 §2.4 ordering)
  defp create([], _projects, _now), do: {[], []}

  defp create(new, projects, now) do
    new
    |> Enum.group_by(&projects[&1.env_id])
    |> Enum.flat_map(fn {project_id, aggs} ->
      numbers = ProjectCounter.take(project_id, length(aggs))
      for {a, n} <- Enum.zip(aggs, numbers), do: insert(a, project_id, n, now)
    end)
    |> Enum.split_with(&(elem(&1, 0) == :created))
    |> then(fn {c, r} -> {Enum.map(c, &elem(&1, 1)), Enum.map(r, &elem(&1, 1))} end)
  end

  defp insert(a, project_id, number, now) do
    {count, _} =
      Repo.insert_all(Issue, [new_row(a, project_id, number, now)],
        on_conflict: :nothing,
        conflict_target: [:id]
      )

    if count == 1, do: {:created, a}, else: {:raced, a}
  end

  defp new_row(a, project_id, number, now),
    do: %{
      id: a.issue_id,
      env_id: a.env_id,
      project_id: project_id,
      short_number: number,
      fingerprint: a.fingerprint,
      grouping_version: Grouping.version(),
      title: a.title,
      culprit: a.culprit,
      platform: a.platform,
      level: a.level,
      status: "unresolved",
      substatus: "new",
      priority: a.priority,
      assignee_member_id: assignee(a.assignee),
      first_seen_at: a.first_ts,
      last_seen_at: a.last_ts,
      times_seen: a.count,
      first_release: blank(a.first_release),
      last_release: blank(a.last_release),
      reprocessed: false,
      links: [],
      suspect_commits: suspects(blank(a.first_release), a),
      inserted_at: now,
      updated_at: now
    }

  defp assignee(nil), do: nil

  defp assignee(member_id) do
    if Ket.Tenancy.enabled_member(member_id), do: member_id
  end

  # 14 §5.3: the in-app frame paths of the issue in `release`; the commits are ranked once the release has them
  defp suspects(release, %{paths: [_ | _] = paths}) when is_binary(release) and release != "",
    do: %{"release" => release, "paths" => paths}

  defp suspects(_release, _a), do: nil

  defp blank(""), do: nil
  defp blank(r), do: r

  # returns `{issue, issue_id, release}` when the touch regressed the issue
  defp update(nil, _a, _now), do: nil

  defp update(issue, a, now) do
    stale? = DateTime.diff(now, issue.last_seen_at, :second) > @day_s
    later? = DateTime.compare(a.last_ts, issue.last_seen_at) != :lt

    changes = %{
      last_seen_at: Enum.max([issue.last_seen_at, a.last_ts], DateTime),
      first_seen_at: Enum.min([issue.first_seen_at, a.first_ts], DateTime),
      times_seen: issue.times_seen + a.count,
      last_release:
        if(later? and a.last_release != "", do: a.last_release, else: issue.last_release),
      first_release: issue.first_release || blank(a.first_release),
      level: IssueState.worst(issue.level, a.level),
      priority: if(stale?, do: a.priority, else: max(issue.priority, a.priority)),
      updated_at: now
    }

    compare = fn x, y -> Releases.compare(x, y, Releases.first_seen(issue.project_id, [x, y])) end

    {changes, regressed} =
      case IssueState.regression(issue, a, compare) do
        nil ->
          {changes, nil}

        hit ->
          {fields, data} = IssueState.regressed(issue, hit, now)

          Repo.insert_all(IssueActivity, [
            IssueActivity.row(issue.id, "regression", {"system", nil}, data, now)
          ])

          changes = Map.merge(changes, fields)

          changes =
            case suspects(data["release"], a) do
              nil -> changes
              sc -> Map.put(changes, :suspect_commits, sc)
            end

          {changes, {issue.env_id, issue.id, data["release"]}}
      end

    Repo.update_all(from(i in Issue, where: i.id == ^issue.id), set: Map.to_list(changes))
    regressed
  end

  defp notify(%{created: created, regressed: regressed}) do
    for a <- created do
      :telemetry.execute([:ket, :crashes, :issue, :created], %{count: 1}, %{env_id: a.env_id})

      Phoenix.PubSub.broadcast(
        Ket.PubSub,
        "iss:" <> a.env_id,
        {:issue_created, a.env_id, a.issue_id}
      )
    end

    for {env, id, release} <- regressed do
      :telemetry.execute([:ket, :crashes, :issue, :regressed], %{count: 1}, %{env_id: env})
      Phoenix.PubSub.broadcast(Ket.PubSub, "iss:" <> env, {:issue_regressed, env, id, release})
    end

    :ok
  end

  defp events(by_env) do
    for {env, evs} <- by_env, chunk <- Enum.chunk_every(Enum.reverse(evs), 1000) do
      case Ket.Ingest.ingest_internal(env, %{"events" => chunk}, trust_timestamps: true) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.warning("crash issue writer: $crash events dropped: #{inspect(e.code)}")
      end
    end

    :ok
  rescue
    e -> Logger.warning("crash issue writer: $crash events dropped: #{Exception.message(e)}")
  end
end
