defmodule Ket.Pipelines do
  @moduledoc """
  Batch exports (02 §12.1): an environment's destinations (`Ket.Pipelines.Destination`, `whk_` ids) and their
  runs (`Ket.Pipelines.Run`, `exr_` ids), executed in ClickHouse by `Ket.Pipelines.Export`; ad-hoc exports
  (02 §12.2, `Ket.Pipelines.AdhocExport`) written to `Ket.Storage`.

  Scheduling: `Ket.Pipelines.Jobs.Schedule` (cron, every 5 minutes) gives each enabled destination one run per
  window `[t, t + interval)` once `t + interval + 10 min` (the lateness) has passed. A destination's cursor
  (`next_window_at`) and the runs it creates move in one transaction, and `export_runs` is unique per
  `(destination_id, window_start)`, so every window gets exactly one run row: none skipped, none twice. A tick
  creates at most 48 runs per destination, so a destination created with a `start_at` in the past (backfill,
  at most 365 days) catches up over several ticks; windows older than two intervals run as backfill (lower Oban
  priority in the `exports` queue). `backfill/3` queues a bounded range of past windows by hand (at most 1000
  windows per call, never past the cursor), re-running finished windows when asked.

  Pause: `pause_destination/2` stops scheduling (runs already queued still run; cancel them with `cancel_run/2`);
  `resume_destination/3` restarts it, catching up the paused windows unless `skip_paused: true` moves the cursor
  to the current window.

  Runs: `Ket.Pipelines.Jobs.Export` (queue `exports: 2`, args `run_id` only: credentials never pass through job
  args) re-checks the destination address against the egress guard, then writes each table. A retry reuses the
  run and its file names, and writes truncate, so it overwrites instead of duplicating; rows of a window can
  still repeat downstream when a retried ingest batch is not merged yet, and every row carries `uuid` for dedup.
  After the last attempt the run is `failed` and `retry_run/2` queues it again. A setting that cannot work (a
  selected or filtered column the table lacks) fails the run at once. `cancel_run/2` marks the run cancelled and
  kills its running ClickHouse statements (`KILL QUERY` by the `<run_id>-` query id prefix).

  Observability: every finished attempt emits `[:ket, :exports, :run, :finish]` (measurements `duration_ms`,
  `rows`; metadata `status`, `kind`, `table_count`) and an info log line (ids, status, rows; never URLs or
  credentials). A succeeded or failed run sends the webhook event `export.succeeded` / `export.failed`
  (`Ket.Webhooks`) to the environment's subscribed endpoints; ad-hoc exports send the same events with
  `object.kind = "adhoc"` and a 24 h download link.

  Credentials: stored like the webhook signing secret, in plain columns until `Ket.Vault` exists (01 §13), never
  rendered, logged (`Inspect` and `redact`), audited (`sensitive_inputs`) or put in job args; ClickHouse gets
  them as bound query parameters in a multipart POST body, which neither `system.query_log` nor the request URI
  that ClickHouse and proxies log carries.

  Egress: ClickHouse makes the outbound request, so the destination host passes `Ket.Egress.resolve/2` when it is
  stored and before each run: loopback, link-local and metadata always blocked, private ranges unless
  `KET_EXPORTS_ALLOW_PRIVATE_NETWORK=true`, `config :ket, Ket.Pipelines, allow_hosts: [...]` exempts exact hosts.
  shortcut: ClickHouse resolves the host again (a DNS-rebinding window between the check and its request); pin
  the address with a ClickHouse-side proxy or `remote_host_filter` when that matters for an install.

  Ad-hoc exports (`create_adhoc/3`): `Ket.Pipelines.Jobs.Adhoc` (queue `exports`) streams a SQL editor query
  (as the environment's ClickHouse user, `Ket.Insights.SQL.export_statement/2`) in CSVWithNames, JSONEachRow or
  Parquet straight into a `Ket.Storage` object, or writes an insight result (`Ket.Insights.run/2`) as CSV (series
  results) or JSON. At most `config :ket, Ket.Pipelines, adhoc_max_rows:` rows (default 10M; ClickHouse's
  `max_result_rows` fails the export past it). The object is kept 7 days (`Jobs.Expire`, hourly, deletes it after
  that); `adhoc_download/2` mints a 24 h link while it exists.

  Not yet (02 §12): BigQuery (needs `Ket.Vault`), Snowflake and Postgres destinations (later); ad-hoc exports to
  an S3 `Ket.Storage` (the FS backend is the only one).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Actor,
      Ket.Cohorts,
      Ket.Egress,
      Ket.Error,
      Ket.Groups,
      Ket.ID,
      Ket.Insights,
      Ket.Query,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [AdhocExport, Destination, Run, Sign]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Repo, Storage}
  alias Ket.Insights.Saved
  alias Ket.Insights.SQL, as: InsightsSQL
  alias Ket.Pipelines.{AdhocExport, Destination, Export, Run}
  alias Ket.Pipelines.Jobs
  alias Ket.Query.Ast.Filter

  @lateness 600
  @max_per_tick 48
  @max_backfill_days 365
  @max_backfill_windows 1000
  @keep_s 7 * 86_400
  @link_s 86_400

  @doc "Oban queues and cron run by `Ket.Jobs` on `jobs` nodes."
  def jobs,
    do: [
      queues: [exports: 2],
      crontab: [{"*/5 * * * *", Jobs.Schedule}, {"17 * * * *", Jobs.Expire}]
    ]

  @doc "The tables a destination may export."
  def tables, do: Export.tables()

  @type target :: %{org_id: String.t(), project_id: String.t(), env_id: String.t()}

  @doc false
  def egress_opts do
    boot = Application.get_env(:ket, :boot, [])

    [
      allow_private: Keyword.get(boot, :exports_allow_private_network, false),
      allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]
  end

  # --- destinations ----------------------------------------------------------------------------------------------

  @doc """
  Creates a destination of the target environment. `attrs`: `kind`, `url`, `access_key_id`, `secret_access_key`,
  `region`, `tables`, `interval` (`hour` | `day`), `format`, `compression`, `columns`, `filters`, `path_template`,
  `description`, `enabled`, `start_at` (first window; default the current one, at most #{@max_backfill_days} days
  back).
  """
  @spec create_destination(target(), map()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def create_destination(target, attrs) do
    attrs = json_attrs(attrs)
    cs = Destination.changeset(%Destination{}, attrs)

    with {:ok, start} <- start_at(attrs[:start_at], Ecto.Changeset.get_field(cs, :interval)) do
      %Destination{
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id
      }
      |> Destination.changeset(attrs)
      |> Ecto.Changeset.put_change(:next_window_at, start)
      |> Repo.insert()
      |> changeset_result()
    end
  end

  # columns / filters arrive with atom keys from the Op cast; they are stored and checked as JSON
  defp json_attrs(attrs) do
    Enum.reduce([:columns, :filters], attrs, fn k, acc ->
      case Map.fetch(acc, k) do
        {:ok, v} when is_map(v) -> Map.put(acc, k, v |> Jason.encode!() |> Jason.decode!())
        _ -> acc
      end
    end)
  end

  defp start_at(_, nil), do: {:ok, nil}

  defp start_at(nil, interval), do: {:ok, floor_window(DateTime.utc_now(), interval)}

  defp start_at(value, interval) do
    oldest = DateTime.add(DateTime.utc_now(), -@max_backfill_days, :day)

    case cast_time(value) do
      {:ok, at} ->
        if DateTime.before?(at, oldest),
          do: invalid("start_at may be at most #{@max_backfill_days} days back"),
          else: {:ok, floor_window(at, interval)}

      :error ->
        invalid("start_at must be an RFC 3339 time")
    end
  end

  defp cast_time(%DateTime{} = at), do: {:ok, at}

  defp cast_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} -> {:ok, at}
      _ -> :error
    end
  end

  defp cast_time(_), do: :error

  defp floor_window(at, :hour), do: %{at | minute: 0, second: 0, microsecond: {0, 6}}
  defp floor_window(at, :day), do: %{floor_window(at, :hour) | hour: 0}

  defp step(%Destination{interval: :hour}), do: 3_600
  defp step(_), do: 86_400

  @spec list_destinations(target()) :: [Destination.t()]
  def list_destinations(target),
    do: Repo.all(from d in owned(target), order_by: [d.inserted_at, d.id])

  @doc "A page of destinations, oldest first (`limit` / `after`, `Ket.Repo.Page`)."
  @spec page_destinations(target(), keyword()) ::
          {:ok, {[Destination.t()], String.t() | nil}} | {:error, Error.t()}
  def page_destinations(target, opts),
    do: Repo.Page.query(owned(target), [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])

  @spec get_destination(target(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def get_destination(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Destination.__schema__(:type, :id), id),
         %Destination{} = d <- Repo.one(from d in owned(target), where: d.id == ^id) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "export destination not found")}
    end
  end

  @doc """
  Updates a destination; changing `kind` or the URL scheme, host or port drops the stored credentials unless new
  ones come in the same call. Changing `interval` needs the cursor on a boundary of the new interval once the
  destination has runs (a misaligned cursor would give windows overlapping the exported ones); without runs the
  cursor is floored to it.
  """
  @spec update_destination(target(), String.t(), map()) ::
          {:ok, Destination.t()} | {:error, Error.t()}
  def update_destination(target, id, attrs) do
    with {:ok, d} <- get_destination(target, id),
         cs = Destination.changeset(d, json_attrs(attrs)),
         {:ok, cs} <- realign(d, cs) do
      cs |> Repo.update() |> changeset_result()
    end
  end

  defp realign(d, cs) do
    with interval when interval in [:hour, :day] <-
           cs.valid? && Ecto.Changeset.get_change(cs, :interval),
         at = floor_window(d.next_window_at, interval),
         false <- DateTime.compare(at, d.next_window_at) == :eq do
      if Repo.exists?(from r in Run, where: r.destination_id == ^d.id),
        do:
          invalid(
            "the next window starts at #{DateTime.to_iso8601(d.next_window_at)}, not on a #{interval} boundary; " <>
              "change the interval when it does, or create a new destination"
          ),
        else: {:ok, Ecto.Changeset.put_change(cs, :next_window_at, at)}
    else
      _ -> {:ok, cs}
    end
  end

  @doc "Pauses scheduling (`enabled: false`); queued runs still run."
  @spec pause_destination(target(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def pause_destination(target, id) do
    with {:ok, d} <- get_destination(target, id),
         do: d |> Ecto.Changeset.change(enabled: false) |> Repo.update() |> changeset_result()
  end

  @doc """
  Resumes scheduling. Opts: `skip_paused: true` moves the cursor to the current window, so the windows of the pause
  are not exported (they can still be backfilled).
  """
  @spec resume_destination(target(), String.t(), keyword()) ::
          {:ok, Destination.t()} | {:error, Error.t()}
  def resume_destination(target, id, opts \\ []) do
    with {:ok, d} <- get_destination(target, id) do
      current = floor_window(DateTime.utc_now(), d.interval)

      changes =
        if opts[:skip_paused] && DateTime.before?(d.next_window_at, current),
          do: [enabled: true, next_window_at: current],
          else: [enabled: true]

      d |> Ecto.Changeset.change(changes) |> Repo.update() |> changeset_result()
    end
  end

  @doc "Soft-deletes the destination; its pending and running runs are cancelled (running statements killed)."
  @spec delete_destination(target(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def delete_destination(target, id) do
    with {:ok, d} <- get_destination(target, id) do
      now = DateTime.utc_now()
      runs = from(r in Run, where: r.destination_id == ^d.id and r.status in [:pending, :running])
      running = Repo.all(from r in runs, where: r.status == :running, select: r.id)
      Repo.update_all(runs, set: [status: :cancelled, finished_at: now, updated_at: now])

      # a running run stops writing to the deleted destination: its statements are killed after the commit
      Repo.after_commit(fn -> Enum.each(running, &kill(&1 <> "-")) end)

      d
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), enabled: false)
      |> Repo.update()
      |> changeset_result()
    end
  end

  @doc """
  Writes and removes a tiny probe object at the destination (`Ket.Pipelines.Export.probe/2`): `%{ok, path,
  removed, error, latency_ms}`. Nothing is stored; the error text never carries the credentials.
  """
  @spec test_destination(target(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def test_destination(target, id) do
    with {:ok, d} <- get_destination(target, id) do
      case Destination.check_target(d) do
        :ok ->
          result = Export.probe(d, ctx(d))
          {:ok, %{result | error: result.error && error_message(result.error, d)}}

        {:error, message} ->
          {:ok, %{ok: false, path: nil, removed: false, error: message, latency_ms: 0}}
      end
    end
  end

  # the env id comes from the resolved Op target, never from the caller's input
  defp owned(%{env_id: env_id}) when is_binary(env_id),
    do: from(d in Destination, where: d.env_id == ^env_id and is_nil(d.deleted_at))

  # --- runs --------------------------------------------------------------------------------------------------------

  @doc "The newest runs of the environment, optionally of one destination (at most `limit`, capped at 100)."
  @spec list_runs(target(), String.t() | nil, pos_integer()) :: [Run.t()]
  def list_runs(target, destination_id \\ nil, limit \\ 50) do
    q = from r in runs_query(target, destination_id), order_by: [desc: r.window_start, desc: r.id]
    Repo.all(from r in q, limit: ^min(limit, 100))
  end

  @doc "A page of runs, newest window first (`limit` / `after`, `Ket.Repo.Page`), optionally of one destination."
  @spec page_runs(target(), String.t() | nil, keyword()) ::
          {:ok, {[Run.t()], String.t() | nil}} | {:error, Error.t()}
  def page_runs(target, destination_id, opts),
    do:
      Repo.Page.query(
        runs_query(target, destination_id),
        [desc: :window_start, desc: :id],
        opts[:limit],
        opts[:after]
      )

  defp runs_query(%{env_id: env_id}, destination_id) do
    q = from r in Run, where: r.env_id == ^env_id

    case destination_id &&
           Ecto.Type.cast(Run.__schema__(:type, :destination_id), destination_id) do
      nil -> q
      {:ok, id} -> from r in q, where: r.destination_id == ^id
      :error -> from r in q, where: false
    end
  end

  @spec get_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def get_run(%{env_id: env_id}, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Run.__schema__(:type, :id), id),
         %Run{} = r <- Repo.one(from r in Run, where: r.id == ^id and r.env_id == ^env_id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "export run not found")}
    end
  end

  @doc """
  Cancels a pending or running run. A running one has its ClickHouse statements killed (after the commit, by the
  `<run_id>-` query id prefix) and stops before its next table.
  """
  @spec cancel_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def cancel_run(target, id) do
    with {:ok, r} <- get_run(target, id), do: cancel(r)
  end

  defp cancel(%Run{status: s} = r) when s in [:pending, :running] do
    case set_if_running(r, status: :cancelled, finished_at: DateTime.utc_now()) do
      {0, _} ->
        conflict("the run finished meanwhile")

      _ ->
        cancelled(r, s)
    end
  end

  defp cancel(_r), do: conflict("only a pending or running run can be cancelled")

  defp cancelled(r, was) do
    if was == :running, do: Repo.after_commit(fn -> kill(r.id <> "-") end)
    emit(r, :cancelled, 0, 0)
    {:ok, Repo.get!(Run, r.id)}
  end

  # KILL QUERY on the batch pool, where the export's statements run; a missing query is fine
  defp kill(prefix) do
    Task.start(fn -> kill_now(prefix, "ASYNC") end)
    :ok
  end

  defp kill_now(prefix, mode) do
    conn = Keyword.get(Application.get_env(:ket, __MODULE__, []), :conn, :batch)

    Ket.Analytics.cancel(prefix, conn: conn, prefix: true, sync: mode == "SYNC", timeout: 60_000)
  end

  @doc """
  Queues a failed or cancelled run again (same window, same files), or a `running` one whose job is gone (its
  Oban job timed out or was discarded mid-run); its leftover statements are killed first.
  """
  @spec retry_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def retry_run(target, id) do
    with {:ok, r} <- get_run(target, id),
         :ok <- retryable(r) do
      if r.status == :running, do: kill_now(r.id <> "-", "SYNC")
      {:ok, requeue(r)}
    end
  end

  # the run row and its job move together: a pending run always has a job
  defp requeue(r) do
    {:ok, r} =
      Repo.transact_write(fn ->
        {:ok, r} =
          r
          |> Ecto.Changeset.change(status: :pending, attempts: 0, error: nil, finished_at: nil)
          |> Repo.update()

        {:ok, _} = Oban.insert(Jobs.Export.new(%{run_id: r.id}, priority: priority(r)))
        {:ok, r}
      end)

    r
  end

  defp retryable(%Run{status: s} = r) when s in [:failed, :cancelled, :running] do
    cond do
      s == :running and live_job?(r.id) ->
        conflict("the run is still running")

      match?(%Destination{deleted_at: nil}, Repo.get(Destination, r.destination_id)) ->
        :ok

      true ->
        conflict("the destination is deleted")
    end
  end

  defp retryable(_),
    do: conflict("only a failed, cancelled or orphaned running run can be retried")

  # literal states (the Postgres column is an enum)
  defp live_job?(run_id) do
    from(j in Oban.Job,
      where:
        j.worker == "Ket.Pipelines.Jobs.Export" and
          j.state in ["available", "scheduled", "executing", "retryable"],
      select: j.args
    )
    |> Repo.all()
    |> Enum.any?(&(&1["run_id"] == run_id))
  end

  defp priority(%Run{backfill: true}), do: 5
  defp priority(_), do: 0

  @doc """
  Queues the windows of `[from, to)` (RFC 3339 times, floored / ceiled to the interval) as backfill runs: at most
  #{@max_backfill_windows} windows, at most #{@max_backfill_days} days back, never at or past the destination's
  cursor (the scheduler owns those). A window that already has a run is skipped, unless `rerun: true` and the run
  is finished (succeeded, failed or cancelled): then it is queued again. Returns `%{created, requeued, skipped,
  window_start, window_end}`.
  """
  @spec backfill(target(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def backfill(target, id, %{from: from, to: to} = attrs) do
    with {:ok, d} <- get_destination(target, id),
         {:ok, from} <- backfill_time(from, "from"),
         {:ok, to} <- backfill_time(to, "to"),
         {:ok, windows} <- backfill_windows(d, from, to) do
      # every run overlapping the range: a run of another interval (before an interval change) counts too
      existing =
        Repo.all(
          from r in Run,
            where:
              r.destination_id == ^d.id and r.window_start < ^elem(List.last(windows), 1) and
                r.window_end > ^elem(hd(windows), 0)
        )

      counts =
        Enum.reduce(windows, %{created: 0, requeued: 0, skipped: 0}, fn w, acc ->
          outcome = backfill_window(d, w, overlapping(existing, w), attrs[:rerun])
          Map.update!(acc, outcome, &(&1 + 1))
        end)

      {:ok,
       Map.merge(counts, %{
         window_start: elem(hd(windows), 0),
         window_end: elem(List.last(windows), 1)
       })}
    end
  end

  # the run of exactly this window, nil when none overlaps it, :overlap for runs of other windows
  defp overlapping(runs, {s, e}) do
    case Enum.filter(
           runs,
           &(DateTime.before?(&1.window_start, e) and DateTime.after?(&1.window_end, s))
         ) do
      [] ->
        nil

      [r] ->
        if DateTime.compare(r.window_start, s) == :eq and DateTime.compare(r.window_end, e) == :eq,
          do: r,
          else: :overlap

      _ ->
        :overlap
    end
  end

  defp backfill_window(d, w, nil, _rerun?) do
    {:ok, _} = Repo.transact_write(fn -> {:ok, create_run(d, w, true)} end)
    :created
  end

  defp backfill_window(_d, _w, %Run{status: st} = r, true)
       when st in [:succeeded, :failed, :cancelled] do
    requeue(%{r | backfill: true})
    :requeued
  end

  defp backfill_window(_d, _w, _run, _rerun?), do: :skipped

  defp backfill_time(v, name) do
    case cast_time(v) do
      {:ok, at} -> {:ok, at}
      :error -> invalid("#{name} must be an RFC 3339 time")
    end
  end

  defp backfill_windows(d, from, to) do
    step = step(d)
    start = floor_window(from, d.interval)
    oldest = DateTime.add(DateTime.utc_now(), -@max_backfill_days, :day)
    stop = if DateTime.after?(to, d.next_window_at), do: d.next_window_at, else: to

    windows =
      start
      |> Stream.iterate(&DateTime.add(&1, step))
      |> Stream.take_while(&DateTime.before?(&1, stop))
      |> Stream.map(&{&1, DateTime.add(&1, step)})
      |> Enum.take(@max_backfill_windows + 1)

    cond do
      not DateTime.before?(from, to) ->
        invalid("from must be before to")

      DateTime.before?(from, oldest) ->
        invalid("from may be at most #{@max_backfill_days} days back")

      windows == [] ->
        invalid("no window of the range is before the destination's next scheduled window")

      length(windows) > @max_backfill_windows ->
        invalid("at most #{@max_backfill_windows} windows per backfill")

      true ->
        {:ok, windows}
    end
  end

  # --- scheduling --------------------------------------------------------------------------------------------------

  @doc "Creates the due runs of every enabled destination (the cron job); `now` for tests."
  @spec schedule(DateTime.t()) :: :ok
  def schedule(now \\ DateTime.utc_now()) do
    from(d in Destination, where: d.enabled and is_nil(d.deleted_at))
    |> Repo.all()
    |> Enum.each(&schedule_destination(&1, now))
  end

  defp schedule_destination(d, now) do
    step = step(d)

    windows =
      d.next_window_at
      |> Stream.iterate(&DateTime.add(&1, step))
      |> Stream.map(&{&1, DateTime.add(&1, step)})
      |> Stream.take_while(fn {_, to} -> DateTime.diff(now, to) >= @lateness end)
      |> Enum.take(@max_per_tick)

    if windows != [], do: Repo.transact_write(fn -> advance(d, windows, now, step) end)
  end

  defp advance(d, windows, now, step) do
    {_, last} = List.last(windows)

    # the cursor moves only from the value read: a concurrent tick changes nothing
    {moved, _} =
      Repo.update_all(
        from(x in Destination, where: x.id == ^d.id and x.next_window_at == ^d.next_window_at),
        set: [next_window_at: last]
      )

    if moved == 1,
      do: Enum.each(windows, &create_run(d, &1, DateTime.diff(now, elem(&1, 1)) > 2 * step))

    {:ok, :ok}
  end

  defp create_run(d, {from, to}, backfill?) do
    now = DateTime.utc_now()
    id = Ket.ID.generate("exr")

    row = %{
      id: id,
      destination_id: d.id,
      env_id: d.env_id,
      window_start: from,
      window_end: to,
      status: :pending,
      backfill: backfill?,
      attempts: 0,
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Run, [row],
           on_conflict: :nothing,
           conflict_target: [:destination_id, :window_start]
         ) do
      {1, _} ->
        {:ok, _} =
          Oban.insert(
            Jobs.Export.new(%{run_id: id}, priority: priority(%Run{backfill: backfill?}))
          )

      {0, _} ->
        :ok
    end
  end

  # --- running -----------------------------------------------------------------------------------------------------

  @doc false
  # one attempt of a run (`Ket.Pipelines.Jobs.Export`); the result is the Oban result
  def perform(run_id, attempt, max_attempts) do
    case Repo.get(Run, run_id) do
      %Run{status: s} = run when s in [:pending, :running] ->
        # a run left `running` lost its last attempt mid-statement: end the orphaned statements, whose query ids
        # this attempt reuses
        if s == :running, do: kill_now(run.id <> "-", "SYNC")

        case Repo.get(Destination, run.destination_id) do
          %Destination{deleted_at: nil, env_id: env_id} = d when env_id == run.env_id ->
            attempt(run, d, attempt, max_attempts)

          _ ->
            finish(run, :cancelled, %{error: "destination deleted"})
            {:cancel, :destination_deleted}
        end

      _ ->
        :ok
    end
  end

  defp attempt(run, d, attempt, max_attempts) do
    t0 = System.monotonic_time(:millisecond)
    elapsed = fn -> System.monotonic_time(:millisecond) - t0 end

    # a run cancelled since it was read is left alone
    with {1, _} <- set_if_running(run, status: :running, attempts: attempt),
         :ok <- check(d),
         {:ok, tables} <- export_tables(run, d) do
      {:ok, done} = finish(run, :succeeded, %{tables: tables})
      rows = tables |> Map.values() |> Enum.map(& &1.rows) |> Enum.sum()
      emit(%{run | destination_id: d.id}, :succeeded, elapsed.(), rows, d.kind, map_size(tables))
      notify(done, d)
      :ok
    else
      {0, _} ->
        :ok

      :cancelled ->
        :ok

      {:blocked, message} ->
        fail(run, d, message, elapsed.())
        {:cancel, :destination_blocked}

      {:error, {:config, message}} ->
        fail(run, d, message, elapsed.())
        {:cancel, :invalid_config}

      {:error, reason} ->
        message = error_message(reason, d)

        cond do
          # cancelled meanwhile (its statement was killed): not a failure
          match?(%Run{status: :cancelled}, Repo.get(Run, run.id)) ->
            {:cancel, :cancelled}

          attempt >= max_attempts ->
            fail(run, d, message, elapsed.())
            {:error, message}

          true ->
            set_if_running(run, status: :pending, error: message)
            {:error, message}
        end
    end
  end

  defp fail(run, d, message, ms) do
    {:ok, done} = finish(run, :failed, %{error: message})
    emit(run, :failed, ms, 0, d.kind, 0)
    if done.status == :failed, do: notify(done, d)
  end

  defp emit(run, status, ms, rows, kind \\ nil, tables \\ 0) do
    :telemetry.execute([:ket, :exports, :run, :finish], %{duration_ms: ms, rows: rows}, %{
      status: status,
      kind: kind || :batch,
      table_count: tables
    })

    Logger.info(
      "export run #{run.id} of #{run.destination_id} #{status} (#{rows} rows, #{ms} ms)"
    )
  end

  # the webhook event of a finished run, in the transaction of the Oban job's update
  defp notify(%Run{status: status} = r, d) when status in [:succeeded, :failed] do
    type = if status == :succeeded, do: "export.succeeded", else: "export.failed"

    Ket.Webhooks.enqueue(type, r.env_id, system(), %{
      kind: "batch",
      id: r.id,
      destination_id: d.id,
      destination_kind: to_string(d.kind),
      window_start: r.window_start,
      window_end: r.window_end,
      status: to_string(status),
      tables: r.tables,
      error: r.error
    })
  rescue
    # a webhook queue failure must not fail an export that already wrote its files
    e -> Logger.error("export #{r.id}: webhook enqueue failed: #{Exception.message(e)}")
  end

  defp notify(_r, _d), do: :ok

  defp system, do: %Actor{kind: :system, id: "system"}

  defp check(d) do
    case Destination.check_target(d) do
      :ok -> :ok
      {:error, message} -> {:blocked, message}
    end
  end

  # the run's statements end 10 min before the 2 h Oban timeout of `Jobs.Export`, however many tables it has
  @run_budget_ms :timer.minutes(110)

  defp export_tables(run, d) do
    ctx = Map.put(ctx(d), :deadline, System.monotonic_time(:millisecond) + @run_budget_ms)

    Enum.reduce_while(d.tables, {:ok, %{}}, fn table, {:ok, acc} ->
      # cancelled meanwhile: stop before the next table
      with %Run{status: :running} <- Repo.get(Run, run.id),
           {:ok, manifest} <- Export.table(table, d, run, ctx) do
        {:cont, {:ok, Map.put(acc, table, Map.take(manifest, [:rows, :files, :schema_hash]))}}
      else
        %Run{} -> {:halt, :cancelled}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp ctx(d) do
    conf = Application.get_env(:ket, __MODULE__, [])
    {:ok, env_bin} = Ket.ID.decode(d.env_id, "env")
    {:ok, env} = Ecto.UUID.load(env_bin)

    %{
      conn: Keyword.get(conf, :conn, :batch),
      database: Keyword.get(conf, :database) || database(),
      canon_fn: conf[:canon_fn] || Ket.Query.canon_fn(),
      cluster: Keyword.get(conf, :cluster, Application.get_env(:ket, :boot, [])[:ch_cluster]),
      env: env
    }
  end

  # the database `Ket.Analytics.CH.Migrator` created for `KET_CH_URL`; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] do
      nil ->
        "ket"

      url ->
        case String.trim_leading(URI.parse(url).path || "", "/") do
          "" -> "ket"
          db -> db
        end
    end
  end

  # a ClickHouse error text can quote the URL or an S3 response; the credentials never stay in it
  defp error_message(%{code: code, message: message}, d) when is_integer(code),
    do: "clickhouse error #{code}: " <> scrub(message, d)

  defp error_message(:invalid_identifier, _d), do: "invalid database or function name"
  defp error_message(message, d) when is_binary(message), do: scrub(message, d)
  defp error_message(reason, _d), do: Error.ch_unavailable(__MODULE__, reason).message

  defp scrub(message, d) do
    message = to_string(message)

    message =
      case Export.secrets(d) do
        [] -> message
        secrets -> String.replace(message, secrets, "[redacted]")
      end

    String.slice(message, 0, 500)
  end

  defp finish(run, status, fields) do
    set_if_running(
      run,
      Map.to_list(Map.merge(%{status: status, finished_at: DateTime.utc_now()}, fields))
    )

    {:ok, Repo.get!(Run, run.id)}
  end

  # a run cancelled meanwhile stays cancelled
  defp set_if_running(run, fields) do
    Repo.update_all(
      from(r in Run, where: r.id == ^run.id and r.status in [:pending, :running]),
      set: [updated_at: DateTime.utc_now()] ++ fields
    )
  end

  # --- ad-hoc exports (02 §12.2) -----------------------------------------------------------------------------------

  @sql_formats [:csv, :jsonl, :parquet]
  @insight_formats [:csv, :json]
  # `insights.export` files (15 §6.5): written by the Op's own encoders, `file_writer/0`
  @file_formats [:csv, :json, :xlsx, :svg, :png, :pdf]
  # `dashboards.export` files (15 §6.1), `Ket.Ops.Dashboards.Export`
  @dashboard_formats [:xlsx, :svg, :png, :pdf]
  # `reports.export` files (15 §6.8), written synchronously from a run's frozen results (`record_adhoc/3`)
  @report_formats [:xlsx, :svg, :zip, :png, :pdf]

  @doc """
  Queues an ad-hoc export of the target environment. `attrs`: `source` (`%{kind: "sql", query, dialect,
  params, variables}` or `%{kind: "insight", query: <insight query>}`), `format`, `filename` (optional, without
  extension), `queue` (default true; false when the caller runs `perform_adhoc/3` itself, so no job races it).
  `actor` is recorded as the creator.
  """
  @spec create_adhoc(target(), Actor.t(), map()) :: {:ok, AdhocExport.t()} | {:error, Error.t()}
  def create_adhoc(target, %Actor{} = actor, attrs) do
    source = attrs.source |> Jason.encode!() |> Jason.decode!()
    format = String.to_existing_atom(to_string(attrs.format))

    with :ok <- adhoc_format(source["kind"], format),
         :ok <- adhoc_source(source),
         {:ok, name} <- filename(attrs[:filename], format) do
      x =
        Repo.insert!(%AdhocExport{
          org_id: target.org_id,
          project_id: target.project_id,
          env_id: target.env_id,
          status: :pending,
          source: source,
          format: format,
          filename: name,
          created_by: actor.id
        })

      if attrs[:queue] != false, do: {:ok, _} = Oban.insert(Jobs.Adhoc.new(%{id: x.id}))
      {:ok, x}
    end
  end

  defp adhoc_format("sql", f) when f in @sql_formats, do: :ok
  defp adhoc_format("insight", f) when f in @insight_formats, do: :ok
  defp adhoc_format("insight_file", f) when f in @file_formats, do: :ok

  defp adhoc_format("insight_file", _f),
    do: invalid("an insight file is #{Enum.join(@file_formats, ", ")}")

  defp adhoc_format("dashboard_file", f) when f in @dashboard_formats, do: :ok

  defp adhoc_format("dashboard_file", _f),
    do: invalid("a dashboard file is #{Enum.join(@dashboard_formats, ", ")}")

  defp adhoc_format("report_file", f) when f in @report_formats, do: :ok
  defp adhoc_format("broadcast_file", f) when f in [:csv, :xlsx], do: :ok
  defp adhoc_format("broadcast_file", _f), do: invalid("a broadcast stats file is csv or xlsx")

  defp adhoc_format("report_file", _f),
    do: invalid("a report file is #{Enum.join(@report_formats, ", ")}")

  defp adhoc_format(kind, _f) when kind in ["sql", "insight"],
    do:
      invalid(
        "a #{kind} export is #{Enum.join(if(kind == "sql", do: @sql_formats, else: @insight_formats), ", ")}"
      )

  defp adhoc_format(_, _), do: invalid("source.kind must be sql or insight")

  # the query itself is checked when it runs (translation, the insight validator); here its shape
  defp adhoc_source(%{"kind" => "sql", "query" => q})
       when is_binary(q) and byte_size(q) in 1..65_536,
       do: :ok

  defp adhoc_source(%{"kind" => "sql"}), do: invalid("source.query must be the SQL text")

  defp adhoc_source(%{"kind" => "insight", "query" => q} = s)
       when is_map(q) and map_size(s) == 2,
       do: :ok

  defp adhoc_source(%{"kind" => "insight"}),
    do: invalid("source.query must be an insights.query input (no dialect, params or variables)")

  # built by `insights.export` itself, never by a caller
  defp adhoc_source(%{"kind" => "insight_file", "source" => %{}}), do: :ok
  defp adhoc_source(%{"kind" => "dashboard_file", "tiles" => t}) when is_list(t), do: :ok
  defp adhoc_source(%{"kind" => "report_file", "run_id" => id}) when is_binary(id), do: :ok

  defp filename(nil, format), do: {:ok, "export.#{ext(format)}"}

  defp filename(name, format) when is_binary(name) do
    if name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\- ]{0,99}\z/,
      do: {:ok, "#{name}.#{ext(format)}"},
      else: invalid("filename may hold letters, digits, space and ._- (at most 100)")
  end

  defp ext(:jsonl), do: "jsonl"
  defp ext(f), do: Atom.to_string(f)

  @doc """
  Records a file an `insights.export` call already wrote synchronously (15 §6.5) as a succeeded ad-hoc export, so
  it is listed, kept 7 days (or `keep_s` seconds) and downloaded like the async ones. `attrs`: `source`
  (`%{kind: "insight_file", ...}`), `format`, `filename` (without extension), `body`, `rows`, optional `keep_s`.
  Returns the row; no webhook (the caller has the file).
  """
  @spec record_adhoc(target(), Actor.t(), map()) :: {:ok, AdhocExport.t()} | {:error, Error.t()}
  def record_adhoc(target, %Actor{} = actor, attrs) do
    format = attrs.format
    source = attrs.source |> Jason.encode!() |> Jason.decode!()

    with :ok <- adhoc_format(source["kind"], format),
         {:ok, name} <- filename(attrs[:filename], format) do
      now = DateTime.utc_now()
      id = Ket.ID.generate("exr")
      key = Storage.key(target, "exports", id, ext(format), now)

      case Storage.put(key, attrs.body) do
        {:ok, bytes} ->
          {:ok,
           Repo.insert!(%AdhocExport{
             id: id,
             org_id: target.org_id,
             project_id: target.project_id,
             env_id: target.env_id,
             status: :succeeded,
             source: source,
             format: format,
             filename: name,
             rows: attrs[:rows],
             bytes: bytes,
             storage_key: key,
             created_by: actor.id,
             finished_at: now,
             expires_at: DateTime.add(now, min(attrs[:keep_s] || @keep_s, @keep_s))
           })}

        {:error, _} ->
          {:error, Error.new(:internal, "could not write the export file")}
      end
    end
  end

  @doc "A page of the environment's ad-hoc exports, newest first (`limit` / `after`)."
  @spec page_adhoc(target(), keyword()) ::
          {:ok, {[AdhocExport.t()], String.t() | nil}} | {:error, Error.t()}
  def page_adhoc(%{env_id: env_id}, opts),
    do:
      Repo.Page.query(
        from(x in AdhocExport, where: x.env_id == ^env_id),
        [desc: :inserted_at, desc: :id],
        opts[:limit],
        opts[:after]
      )

  @spec get_adhoc(target(), String.t()) :: {:ok, AdhocExport.t()} | {:error, Error.t()}
  def get_adhoc(%{env_id: env_id}, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(AdhocExport.__schema__(:type, :id), id),
         %AdhocExport{} = x <-
           Repo.one(from x in AdhocExport, where: x.id == ^id and x.env_id == ^env_id) do
      {:ok, x}
    else
      _ -> {:error, Error.new(:not_found, "export not found")}
    end
  end

  @doc "Cancels a pending or running ad-hoc export (a running one has its ClickHouse query killed)."
  @spec cancel_adhoc(target(), String.t()) :: {:ok, AdhocExport.t()} | {:error, Error.t()}
  def cancel_adhoc(target, id) do
    with {:ok, x} <- get_adhoc(target, id), do: cancel_export(x)
  end

  defp cancel_export(%AdhocExport{status: s} = x) when s in [:pending, :running] do
    adhoc_set(x, status: :cancelled, finished_at: DateTime.utc_now())
    if s == :running, do: Repo.after_commit(fn -> kill(x.id) end)
    {:ok, Repo.get!(AdhocExport, x.id)}
  end

  defp cancel_export(_x), do: conflict("only a pending or running export can be cancelled")

  @doc "A download link (24 h) for a succeeded ad-hoc export whose file is still kept."
  @spec adhoc_download(target(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def adhoc_download(target, id) do
    with {:ok, x} <- get_adhoc(target, id) do
      cond do
        x.status != :succeeded -> conflict("the export has not succeeded")
        is_nil(x.storage_key) -> {:error, Error.new(:gone, "the export file has expired")}
        true -> link(x)
      end
    end
  end

  # the link never outlives the file (share exports keep theirs an hour)
  defp link(x) do
    now = DateTime.utc_now()
    s = if x.expires_at, do: max(min(@link_s, DateTime.diff(x.expires_at, now)), 1), else: @link_s

    case Storage.presign_get(x.storage_key, s, filename: x.filename) do
      {:ok, url} -> {:ok, %{url: url, expires_at: DateTime.add(now, s)}}
      {:error, _} -> {:error, Error.new(:internal, "could not sign the download link")}
    end
  end

  @doc false
  # one attempt of an ad-hoc export (`Ket.Pipelines.Jobs.Adhoc`)
  def perform_adhoc(id, attempt, max_attempts) do
    with %AdhocExport{status: s} = x when s in [:pending, :running] <- Repo.get(AdhocExport, id),
         {1, _} <- adhoc_set(x, status: :running) do
      t0 = System.monotonic_time(:millisecond)
      adhoc_result(x, write_adhoc(x), t0, attempt >= max_attempts)
    else
      _ -> :ok
    end
  end

  defp adhoc_result(x, {:ok, %{rows: rows, bytes: bytes, key: key}}, t0, _last?) do
    now = DateTime.utc_now()

    {n, _} =
      adhoc_set(x,
        status: :succeeded,
        rows: rows,
        bytes: bytes,
        storage_key: key,
        error: nil,
        finished_at: now,
        expires_at: DateTime.add(now, @keep_s)
      )

    # cancelled while writing: the file goes
    if n == 0, do: Storage.delete(key)
    emit_adhoc(x, :succeeded, t0, rows || 0)
    if n == 1, do: notify_adhoc(Repo.get!(AdhocExport, x.id))
    :ok
  end

  defp adhoc_result(x, {:error, message}, t0, last?) do
    cond do
      match?(%AdhocExport{status: :cancelled}, Repo.get(AdhocExport, x.id)) ->
        {:cancel, :cancelled}

      last? or not retryable_adhoc?(message) ->
        adhoc_set(x, status: :failed, error: message, finished_at: DateTime.utc_now())
        emit_adhoc(x, :failed, t0, 0)
        notify_adhoc(Repo.get!(AdhocExport, x.id))
        {:cancel, :failed}

      true ->
        adhoc_set(x, status: :pending, error: message)
        {:error, message}
    end
  end

  # only an unreachable store is worth another attempt; a query error is the query's
  defp retryable_adhoc?(message), do: message == "analytics store unavailable"

  defp emit_adhoc(x, status, t0, rows) do
    ms = System.monotonic_time(:millisecond) - t0

    :telemetry.execute([:ket, :exports, :run, :finish], %{duration_ms: ms, rows: rows}, %{
      status: status,
      kind: :adhoc,
      table_count: 1
    })

    Logger.info("adhoc export #{x.id} #{status} (#{rows} rows, #{ms} ms)")
  end

  defp notify_adhoc(%AdhocExport{status: status} = x) when status in [:succeeded, :failed] do
    type = if status == :succeeded, do: "export.succeeded", else: "export.failed"

    url =
      with :succeeded <- status, {:ok, %{url: url}} <- link(x), do: url, else: (_ -> nil)

    Ket.Webhooks.enqueue(type, x.env_id, system(), %{
      kind: "adhoc",
      id: x.id,
      format: to_string(x.format),
      status: to_string(status),
      rows: x.rows,
      bytes: x.bytes,
      download_url: url,
      error: x.error
    })
  rescue
    e -> Logger.error("adhoc export #{x.id}: webhook enqueue failed: #{Exception.message(e)}")
  end

  defp notify_adhoc(_x), do: :ok

  defp adhoc_set(x, fields) do
    Repo.update_all(
      from(r in AdhocExport, where: r.id == ^x.id and r.status in [:pending, :running]),
      set: [updated_at: DateTime.utc_now()] ++ fields
    )
  end

  defp write_adhoc(%AdhocExport{source: %{"kind" => "sql"} = src} = x) do
    key = Storage.key(x, "exports", x.id, ext(x.format), x.inserted_at)
    conf = Application.get_env(:ket, __MODULE__, [])
    boot = Application.get_env(:ket, :boot, [])

    opts =
      [
        env_id: x.env_id,
        database: Keyword.get(conf, :database) || database(),
        secret: boot[:secret_key_base],
        cluster: boot[:ch_cluster],
        request_id: x.id,
        conn: Keyword.get(conf, :read_conn, :read),
        # what sql.query resolves from the project (Ket.Ops.SQL.Common.run_opts/2): saved views, group types,
        # cohort names, the env's inferred property types
        views: Saved.views(x.project_id),
        group_types: Ket.Groups.type_indexes(x.project_id),
        cohorts: Enum.map(Ket.Cohorts.list(x.project_id), &%{id: &1.id, name: &1.name})
      ] ++ Keyword.take(conf, [:admin_conn])

    opts = Keyword.put(opts, :prop_types, InsightsSQL.prop_types(opts))

    with {:ok, vars} <- variables(src["variables"]),
         input = %{
           query: src["query"],
           dialect: src["dialect"],
           params: src["params"],
           variables: vars
         },
         {:ok, st} <- statement(input, opts) do
      stream_sql(x, st, key, Keyword.get(conf, :read_conn, :read))
    end
  end

  defp write_adhoc(%AdhocExport{source: %{"kind" => "insight", "query" => q}} = x) do
    key = Storage.key(x, "exports", x.id, ext(x.format), x.inserted_at)
    env = Ket.Tenancy.get_environment(x.env_id)
    conf = Application.get_env(:ket, __MODULE__, [])

    opts =
      [
        cache: true,
        config_version: env && env.config_version,
        env_id: x.env_id,
        timezone: Ket.Tenancy.get_project(x.project_id).timezone,
        group_types: Ket.Groups.type_indexes(x.project_id),
        database: Keyword.get(conf, :database) || database(),
        canon_fn: conf[:canon_fn] || Ket.Query.canon_fn(),
        request_id: x.id
      ] ++ if(conf[:read_conn], do: [conn: conf[:read_conn]], else: [])

    with {:ok, result} <- insight(q, opts),
         {:ok, body, rows} <- insight_body(result, x.format) do
      case Storage.put(key, body) do
        {:ok, bytes} -> {:ok, %{rows: rows, bytes: bytes, key: key}}
        {:error, _} -> {:error, "could not write the export file"}
      end
    end
  end

  # `insights.export` (15 §6.5): the Op module renders and encodes; named at run time, as Ket.Ops depends on this
  defp write_adhoc(%AdhocExport{source: %{"kind" => "insight_file"}} = x),
    do: file_writer().write_file(x)

  defp write_adhoc(%AdhocExport{source: %{"kind" => "dashboard_file"}} = x),
    do: Module.concat(["Ket", "Ops", "Dashboards", "Export"]).write_file(x)

  defp write_adhoc(_x), do: {:error, "invalid export source"}

  defp file_writer, do: Module.concat(["Ket", "Ops", "Insights", "Export"])

  defp statement(input, opts) do
    case InsightsSQL.export_statement(input, opts) do
      {:ok, st} -> {:ok, st}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  # the SQL editor's dashboard variables, cast like `sql.query` casts them (filters become `Ast.Filter`s)
  defp variables(nil), do: {:ok, nil}

  defp variables(v) do
    s = %OpenApiSpex.Schema{type: :string}

    schema = %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        date_from: s,
        date_to: s,
        interval: s,
        filters: %OpenApiSpex.Schema{type: :array, items: Filter.schema()}
      },
      additionalProperties: false
    }

    case OpenApiSpex.cast_value(v, schema) do
      {:ok, cast} -> {:ok, cast}
      {:error, _} -> {:error, "invalid source.variables"}
    end
  end

  defp insight(q, opts) do
    case Ket.Insights.run(q, opts) do
      {:ok, result} -> {:ok, result}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  defp insight_body(result, :json), do: {:ok, Jason.encode!(result), nil}

  # series results (trends, stickiness, lifecycle): one row per series point
  defp insight_body(%{series: series}, :csv) when is_list(series) do
    rows =
      for s <- series, {bucket, value} <- points(s) do
        name = s[:label] || s[:event] || s[:series]
        [csv(name), ",", csv(s[:breakdown]), ",", csv(bucket), ",", csv(value), "\r\n"]
      end

    {:ok, ["series,breakdown,bucket,value\r\n" | rows], length(rows)}
  end

  defp insight_body(_result, :csv),
    do: {:error, "this insight kind has no series; export it as json"}

  defp points(%{data: [%{} | _] = data}), do: Enum.map(data, &{&1[:bucket], &1[:value]})

  defp points(%{data: data, labels: labels}) when is_list(data) and is_list(labels),
    do: Enum.zip(labels, data)

  defp points(_), do: []

  defp csv(nil), do: ""
  defp csv(v) when is_number(v), do: to_string(v)

  defp csv(v) do
    s = to_string(v)

    if String.contains?(s, [",", "\"", "\r", "\n"]),
      do: ["\"", String.replace(s, "\"", "\"\""), "\""],
      else: s
  end

  # streams the result body straight into the object; rows from ClickHouse's final summary header
  defp stream_sql(x, st, key, conn) do
    max_rows = Keyword.get(Application.get_env(:ket, __MODULE__, []), :adhoc_max_rows, 10_000_000)

    settings =
      Keyword.merge(st.settings,
        query_id: x.id,
        max_result_rows: max_rows,
        result_overflow_mode: "throw",
        max_execution_time: 1_800,
        # buffer server-side so an error is an error (not a cut file) and the summary header is final
        wait_end_of_query: 1,
        http_write_exception_in_output_format: 0,
        output_format_parquet_compression_method: "zstd",
        output_format_csv_crlf_end_of_line: 1
      )

    format =
      case x.format do
        :csv -> "CSVWithNames"
        :jsonl -> "JSONEachRow"
        :parquet -> "Parquet"
      end

    opts = [format: format, settings: settings, timeout: 1_900_000] ++ st.creds

    with {:ok, sql} <- parquet_safe(x.format, st, conn, settings) do
      stream_to(conn, sql, st, opts, key)
    end
  rescue
    e -> {:error, adhoc_error(e)}
  catch
    :exit, e -> {:error, adhoc_error({:exit, e})}
  end

  # Parquet has no UUID type in ClickHouse 25.8 and JSON goes out as text: those result columns become strings
  defp parquet_safe(:parquet, st, conn, settings) do
    case Ket.Analytics.query(
           {"DESCRIBE TABLE (#{st.sql})", st.params},
           [conn: conn] ++
             [settings: Keyword.drop(settings, [:query_id, :wait_end_of_query])] ++ st.creds
         ) do
      {:ok, %{rows: rows}} ->
        exprs = Enum.map_join(rows, ", ", fn [name, type | _] -> parquet_expr(name, type) end)
        {:ok, "SELECT #{exprs} FROM (#{st.sql})"}

      {:error, reason} ->
        {:error, adhoc_error(reason)}
    end
  end

  defp parquet_safe(_format, st, _conn, _settings), do: {:ok, st.sql}

  # a result column name is the query author's text: backquoted with \\ and ` escaped
  defp parquet_expr(name, type) do
    q = "`" <> String.replace(String.replace(name, "\\", "\\\\"), "`", "\\`") <> "`"

    cond do
      String.starts_with?(type, "JSON") -> "toJSONString(#{q}) AS #{q}"
      type =~ ~r/\A(Nullable\()?UUID\)?\z/ -> "toString(#{q}) AS #{q}"
      true -> q
    end
  end

  defp stream_to(conn, sql, st, opts, key) do
    result =
      Ket.Analytics.stream({sql, st.params}, [conn: conn] ++ opts, fn chunks ->
        chunks
        |> Stream.map(fn r ->
          Process.put({__MODULE__, :headers}, r.headers)
          r.data
        end)
        |> then(&Storage.put(key, &1))
      end)

    case result do
      {:ok, {:ok, bytes}} -> {:ok, %{rows: summary_rows(), bytes: bytes, key: key}}
      {:ok, {:error, reason}} -> {:error, adhoc_error(reason)}
      {:error, reason} -> {:error, adhoc_error(reason)}
    end
  rescue
    e -> {:error, adhoc_error(e)}
  catch
    :exit, e -> {:error, adhoc_error({:exit, e})}
  end

  defp summary_rows do
    with headers when is_list(headers) <- Process.delete({__MODULE__, :headers}),
         {_, json} <- List.keyfind(headers, "x-clickhouse-summary", 0),
         {:ok, %{"result_rows" => n}} <- Jason.decode(json),
         {rows, ""} <- Integer.parse(to_string(n)) do
      rows
    else
      _ -> nil
    end
  end

  defp adhoc_error(%Ket.Analytics.Error{kind: :row_limit}),
    do: "the result exceeds the export row limit"

  defp adhoc_error(%Ket.Analytics.Error{kind: :cancelled}), do: "the export was cancelled"

  defp adhoc_error(%Ket.Analytics.Error{code: code, message: m}) when is_integer(code),
    do: "query failed (clickhouse error #{code}): " <> String.slice(to_string(m), 0, 500)

  defp adhoc_error(%Error{message: m}), do: m
  defp adhoc_error(reason), do: Error.ch_unavailable(__MODULE__, reason).message

  @doc """
  Deletes the files of ad-hoc exports past their keep time, and the partial files of writes killed mid-way
  (older than 1 h, past the 35 min `Jobs.Adhoc` timeout) (the hourly cron).
  """
  @spec expire(DateTime.t()) :: :ok
  def expire(now \\ DateTime.utc_now()) do
    Storage.sweep_partial("exports", 3_600)

    from(x in AdhocExport,
      where: not is_nil(x.storage_key) and x.expires_at < ^now,
      limit: 1000
    )
    |> Repo.all()
    |> Enum.each(fn x ->
      if Storage.delete(x.storage_key) == :ok,
        do: Repo.update_all(from(r in AdhocExport, where: r.id == ^x.id), set: [storage_key: nil])
    end)
  end

  defp changeset_result({:ok, _} = ok), do: ok
  defp changeset_result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  defp invalid(message), do: {:error, Error.new(:invalid_input, message)}
  defp conflict(message), do: {:error, Error.new(:conflict, message)}
end
