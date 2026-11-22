defmodule Ket.Scripts.Schedules do
  @moduledoc """
  Cron schedules of scripts (03 §6.2 `schedules.cron:<name>`, §9.1 `script_schedules`, §10.1).

  A `schedules.cron:<name>` handler (or its `.background` alias) in an env's registry carries
  `schedule: %{cron: "*/5 * * * *", timezone: "Europe/Rome" | nil, catch_up: boolean}` (the script's
  `schedules.cron(name, expr, {timezone}).run = hook({catchUp}, fn)`). `Ket.Scripts.Dispatch.install/2` rejects a
  registry whose cron handlers lack a valid one (`validate_hooks/1`).

  Every minute `Ket.Scripts.Jobs.Scheduler` calls `tick/2`:

    1. **sync**: for every env whose registry this node holds, the rows of `script_schedules` follow its cron
       handlers, one row per (script, name): new ones start at the next occurrence after now, a changed cron or
       time zone recomputes `next_run_at`, removed ones are deleted; `enabled` (the dashboard toggle) is kept. A paused
       or quarantined script keeps its rows, which do not fire (their occurrences pass) until it is resumed. An
       env whose registry is not loaded is left alone (its rows stay, nothing fires), so a cold cluster that has not
       reloaded registries yet never loses schedules.
    2. **fire**: every enabled row with `next_run_at <= now` inserts one `Ket.Scripts.Jobs.Cron` job per due
       occurrence, unique on `schedule_key = <env>:<script_id>:<name>:<occurrence ISO>`, then advances
       `next_run_at` with a compare-and-set on its old value. A crash between the two re-inserts the same keys,
       which dedupe, so an occurrence fires at most once even across restarts and leader changes.

  Missed runs (03 §6.2): an occurrence more than #{120} s late (downtime, a disabled schedule) is skipped unless the
  handler set `catchUp: true`, which fires every missed occurrence, at most #{100} per schedule and tick (the rest
  follow on the next ticks). Occurrences are wall-clock times in the schedule's time zone (default `Etc/UTC`): in a
  DST gap they run at the first instant after it, in a repeated hour once, at the first instant.

  Expressions are Oban's (`Oban.Cron.Expression`): five fields, ranges, steps, lists, names and `@hourly`,
  `@daily`, ... (`@reboot` is not a schedule). Day-of-month and day-of-week must both match.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Repo.Page
  alias Ket.Scripts.{Deployment, HookCatalog, Script}
  alias Ket.Scripts.Jobs.Cron
  alias Oban.Cron.Expression

  @grace_s 120
  @max_runs 100
  @batch 500
  @family "schedules.cron"
  # the longest month per month number (Feb 29 in leap years)
  @month_days {31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}

  defmodule Schedule do
    @moduledoc "A row of `script_schedules`."
    use Ecto.Schema

    @primary_key false
    @timestamps_opts [type: :utc_datetime_usec]
    @type t :: %__MODULE__{}

    schema "script_schedules" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :script_id, :string, primary_key: true
      field :name, :string, primary_key: true
      field :script, :string
      field :cron, :string
      field :timezone, :string
      field :enabled, :boolean, default: true
      field :catch_up, :boolean, default: false
      field :next_run_at, :utc_datetime_usec
      field :last_run_at, :utc_datetime_usec
      timestamps()
    end
  end

  # --- expressions ---------------------------------------------------------------------------------------------

  @doc "Parses a cron expression; `@reboot` and expressions that can never match are invalid."
  @spec parse(term()) :: {:ok, Expression.t()} | {:error, Error.t()}
  def parse(cron) when is_binary(cron) and byte_size(cron) <= 200 do
    case Expression.parse(String.trim(cron)) do
      {:ok, %{reboot?: true}} ->
        invalid("@reboot is not a schedule")

      {:ok, expr} ->
        if Enum.any?(expr.months, &month_matches?(expr, &1)),
          do: {:ok, expr},
          else: invalid("cron #{inspect(cron)} never matches a date")

      {:error, e} ->
        invalid("invalid cron #{inspect(cron)}: #{Exception.message(e)}")
    end
  end

  def parse(_cron), do: invalid("cron must be a string of at most 200 bytes")

  defp month_matches?(expr, m), do: Enum.any?(expr.days, &(&1 <= elem(@month_days, m - 1)))

  @doc "Checks an IANA time zone name (nil is `Etc/UTC`)."
  @spec timezone(term()) :: {:ok, String.t()} | {:error, Error.t()}
  def timezone(nil), do: {:ok, "Etc/UTC"}

  def timezone(tz) when is_binary(tz) do
    case DateTime.shift_zone(DateTime.utc_now(), tz) do
      {:ok, _} -> {:ok, tz}
      {:error, _} -> invalid("unknown time zone #{inspect(tz)}")
    end
  end

  def timezone(_tz), do: invalid("timezone must be an IANA name")

  @doc "Checks a cron expression and its time zone together (`parse/1`, `timezone/1`): `{:ok, expr, tz}`."
  @spec check(term(), term()) :: {:ok, Expression.t(), String.t()} | {:error, Error.t()}
  def check(cron, tz) do
    with {:ok, expr} <- parse(cron), {:ok, tz} <- timezone(tz), do: {:ok, expr, tz}
  end

  @doc "The first occurrence of `expr` in time zone `tz` strictly after the minute of `from` (UTC)."
  @spec next_after(Expression.t(), String.t(), DateTime.t()) :: DateTime.t()
  def next_after(expr, tz, %DateTime{} = from) do
    # Oban steps wall-clock fields; run it on the zone's wall clock labelled UTC, then map the result back
    wall =
      from |> DateTime.shift_zone!(tz) |> DateTime.to_naive() |> DateTime.from_naive!("Etc/UTC")

    naive = expr |> Expression.next_at(wall) |> DateTime.to_naive()

    case DateTime.from_naive(naive, tz) do
      {:ok, dt} ->
        dt

      # a repeated wall minute runs once, at its first instant: past that, the next one after the second pass
      {:ambiguous, a, b} ->
        if DateTime.compare(a, from) == :gt, do: a, else: next_after(expr, tz, b)

      {:gap, _before, first_after} ->
        first_after
    end
    |> DateTime.shift_zone!("Etc/UTC")
    |> usec()
  end

  # the columns are utc_datetime_usec, which wants microsecond precision
  defp usec(%DateTime{microsecond: {us, _}} = t), do: %{t | microsecond: {us, 6}}

  @doc "Validates the `schedule` of every `schedules.cron` handler of a registry's `hooks` map."
  @spec validate_hooks(map()) :: :ok | {:error, Error.t()}
  def validate_hooks(hooks) do
    Enum.find_value(hooks, :ok, fn {id, hs} ->
      if cron_id?(id), do: Enum.find_value(List.wrap(hs), &bad_handler(id, &1))
    end)
  end

  defp bad_handler(id, %{schedule: s}) when is_map(s) do
    with {:ok, _} <- parse(s[:cron]),
         {:ok, _} <- timezone(s[:timezone]),
         true <- s[:catch_up] in [nil, true, false] || invalid("catch_up must be a boolean") do
      nil
    else
      {:error, e} -> {:error, %{e | message: "#{id}: #{e.message}"}}
    end
  end

  defp bad_handler(id, _h), do: invalid("#{id}: a cron handler needs a schedule with its cron")

  defp cron_id?(id), do: match?({:ok, %{family: @family}}, HookCatalog.parse_id(id))

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- the minute tick -----------------------------------------------------------------------------------------

  @doc """
  One scheduler tick at `now`: syncs, then fires the due schedules of the envs in `registries`
  (`%{env_id => compiled registry}`, `Ket.Scripts.Dispatch.Registry`). Returns the number of jobs inserted.
  """
  @spec tick(DateTime.t(), %{String.t() => map()}) :: non_neg_integer()
  def tick(now, registries) do
    now = usec(now)
    row_envs = MapSet.new(Repo.all(from(s in Schedule, distinct: true, select: s.env_id)))

    for {env_id, compiled} <- registries,
        MapSet.member?(row_envs, env_id) or Enum.any?(compiled.hooks, &cron_entry?/1),
        do: sync(env_id, compiled, now)

    # rows of a paused or quarantined script are kept (sync) but do not fire while it has no handler
    handled =
      for {env_id, compiled} <- registries,
          k <- Map.keys(desired(compiled)),
          into: MapSet.new(),
          do: {env_id, k}

    fire_due(now, registries, handled, nil, 0)
  end

  defp cron_entry?({_id, {family, _variant, _hs}}), do: family == @family

  defp fire_due(now, registries, handled, cursor, n) do
    q = from(s in Schedule, where: s.enabled and s.next_run_at <= ^now)

    {:ok, {rows, next}} =
      Page.query(q, [asc: :env_id, asc: :script_id, asc: :name], @batch, cursor)

    n =
      n +
        Enum.sum(
          for r <- rows,
              Map.has_key?(registries, r.env_id),
              do: fire(r, now, MapSet.member?(handled, {r.env_id, {r.script_id, r.name}}))
        )

    if next, do: fire_due(now, registries, handled, next, n), else: n
  end

  # no handler (a paused script): the occurrences pass unfired, so a resume does not replay them
  defp fire(row, now, false) do
    case parse(row.cron) do
      {:ok, expr} -> advance(row, next_after(expr, row.timezone, now), row.last_run_at)
      {:error, _} -> advance(row, DateTime.add(now, 86_400), row.last_run_at)
    end

    0
  end

  defp fire(row, now, true) do
    case parse(row.cron) do
      {:ok, expr} ->
        tz = row.timezone

        start =
          if row.catch_up or DateTime.diff(now, row.next_run_at) <= @grace_s,
            do: row.next_run_at,
            else: next_after(expr, tz, DateTime.add(now, -@grace_s))

        runs =
          start
          |> Stream.iterate(&next_after(expr, tz, &1))
          |> Stream.take_while(&(DateTime.compare(&1, now) != :gt))
          |> Enum.take(@max_runs)

        inserted = Enum.count(runs, &match?({:inserted, _}, enqueue_job(row, &1, key(row, &1))))

        next =
          if length(runs) == @max_runs,
            do: next_after(expr, tz, List.last(runs)),
            else: next_after(expr, tz, now)

        advance(row, next, List.last(runs) || row.last_run_at)
        inserted

      # a stored expression no longer parses (an Oban upgrade): park it until the next sync rewrites it
      {:error, _} ->
        advance(row, DateTime.add(now, 86_400), row.last_run_at)
        0
    end
  end

  defp advance(row, next, last) do
    Repo.update_all(
      from(s in Schedule,
        where:
          s.env_id == ^row.env_id and s.script_id == ^row.script_id and s.name == ^row.name and
            s.next_run_at == ^row.next_run_at
      ),
      set: [next_run_at: next, last_run_at: last, updated_at: DateTime.utc_now()]
    )
  end

  defp key(row, at),
    do: "#{row.env_id}:#{row.script_id}:#{row.name}:#{DateTime.to_iso8601(at)}"

  # --- sync ----------------------------------------------------------------------------------------------------

  @doc """
  Makes the env's `script_schedules` rows follow the cron handlers of its compiled registry (see the moduledoc).
  The deploy pipeline (#52) may call it right after installing a registry; the scheduler calls it every tick.
  """
  @spec sync(String.t(), map(), DateTime.t()) :: :ok
  def sync(env_id, compiled, now \\ DateTime.utc_now()) do
    want = desired(compiled)

    have =
      Map.new(
        Repo.all(from(s in Schedule, where: s.env_id == ^env_id)),
        &{{&1.script_id, &1.name}, &1}
      )

    # a paused or quarantined script keeps its rows (the enabled toggle, last_run_at) until it is resumed
    kept = held_scripts(env_id)

    for {k, row} <- have,
        not Map.has_key?(want, k),
        not MapSet.member?(kept, row.script_id),
        do:
          Repo.delete_all(
            from(s in Schedule,
              where: s.env_id == ^env_id and s.script_id == ^row.script_id and s.name == ^row.name
            )
          )

    for {k, w} <- want, do: upsert(env_id, k, w, have[k], now)
    :ok
  end

  defp held_scripts(env_id) do
    Repo.all(
      from(d in Deployment,
        join: s in Script,
        on: s.id == d.script_id,
        where:
          d.env_id == ^env_id and d.track == :stable and d.branch == "" and
            d.status in [:paused, :quarantined] and is_nil(s.deleted_at),
        select: d.script_id
      )
    )
    |> MapSet.new()
  end

  defp upsert(env_id, {script_id, name}, w, nil, now) do
    Repo.insert!(
      %Schedule{
        env_id: env_id,
        script_id: script_id,
        name: name,
        script: w.script,
        cron: w.cron,
        timezone: w.timezone,
        catch_up: w.catch_up,
        next_run_at: next_after(w.expr, w.timezone, now)
      },
      on_conflict: :nothing,
      conflict_target: [:env_id, :script_id, :name]
    )
  end

  defp upsert(_env_id, _k, w, row, now) do
    changed =
      w
      |> Map.take([:script, :cron, :timezone, :catch_up])
      |> Enum.reject(fn {f, v} -> Map.get(row, f) == v end)

    cond do
      changed == [] ->
        :ok

      Keyword.has_key?(changed, :cron) or Keyword.has_key?(changed, :timezone) ->
        set(row, changed ++ [next_run_at: next_after(w.expr, w.timezone, now)])

      true ->
        set(row, changed)
    end
  end

  # %{{script_id, name} => %{script, cron, timezone, catch_up, expr}}; the first handler of a script wins
  defp desired(compiled) do
    entries =
      for {id, {@family, _variant, hs}} <- Enum.sort(compiled.hooks),
          {:ok, %{key: name}} <- [HookCatalog.parse_id(id)],
          %{schedule: %{} = s} = h <- hs,
          {:ok, expr} <- [parse(s[:cron])],
          {:ok, tz} <- [timezone(s[:timezone])],
          do:
            {{h.script_id, name},
             %{
               script: h.script,
               cron: String.trim(s.cron),
               timezone: tz,
               catch_up: s[:catch_up] == true,
               expr: expr
             }}

    Enum.reduce(entries, %{}, fn {k, v}, acc -> Map.put_new(acc, k, v) end)
  end

  defp set(row, fields) do
    Repo.update_all(
      from(s in Schedule,
        where: s.env_id == ^row.env_id and s.script_id == ^row.script_id and s.name == ^row.name
      ),
      set: fields ++ [updated_at: DateTime.utc_now()]
    )
  end

  # --- the Ops' reads and writes -------------------------------------------------------------------------------

  @doc "A page of the env's schedules by script id and name (`limit`, `after`)."
  @spec list(String.t(), keyword()) ::
          {:ok, {[Schedule.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts) do
    Page.query(
      from(s in Schedule, where: s.env_id == ^env_id),
      [asc: :script_id, asc: :name],
      opts[:limit],
      opts[:after]
    )
  end

  @doc "One schedule, or `not_found`."
  @spec get(String.t(), String.t(), String.t()) :: {:ok, Schedule.t()} | {:error, Error.t()}
  def get(env_id, script_id, name) do
    case Repo.get_by(Schedule, env_id: env_id, script_id: script_id, name: name) do
      nil ->
        {:error, Error.new(:not_found, "no schedule #{inspect(name)} of script #{script_id}")}

      row ->
        {:ok, row}
    end
  end

  @doc """
  Turns a schedule on or off in its env. Turning it on restarts it at the next occurrence after `now`, so the
  runs missed while it was off never fire, even with `catchUp`.
  """
  @spec set_enabled(String.t(), String.t(), String.t(), boolean(), DateTime.t()) ::
          {:ok, Schedule.t()} | {:error, Error.t()}
  def set_enabled(env_id, script_id, name, enabled, now \\ DateTime.utc_now()) do
    with {:ok, row} <- get(env_id, script_id, name),
         :ok <- toggle(row, enabled, now),
         do: get(env_id, script_id, name)
  end

  defp toggle(%{enabled: e}, e, _now), do: :ok

  defp toggle(row, false, _now) do
    set(row, enabled: false)
    :ok
  end

  # a stored cron that no longer parses (an Oban upgrade) is an error, not a crash
  defp toggle(row, true, now) do
    with {:ok, expr} <- parse(row.cron) do
      set(row, enabled: true, next_run_at: next_after(expr, row.timezone, now))
      :ok
    end
  end

  @doc "Runs a schedule now, once, outside its cron (also when disabled); its `next_run_at` is unchanged."
  @spec run_now(String.t(), String.t(), String.t(), DateTime.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def run_now(env_id, script_id, name, now \\ DateTime.utc_now()) do
    with {:ok, row} <- get(env_id, script_id, name) do
      key = "#{key(row, now)}:manual:#{Ket.ID.generate("inv")}"
      {:inserted, job} = enqueue_job(row, now, key)
      {:ok, %{job_id: job.id, key: key, scheduled_at: now}}
    end
  end

  defp enqueue_job(row, at, key) do
    {:ok, job} =
      %{
        "env" => row.env_id,
        "scr" => row.script_id,
        "script" => row.script,
        "name" => row.name,
        "cron" => row.cron,
        "hook" => @family <> ":" <> row.name,
        "at" => DateTime.to_unix(at, :millisecond),
        "key" => key
      }
      |> Cron.new()
      |> Oban.insert()

    if job.conflict?, do: :duplicate, else: {:inserted, job}
  end

  @doc "The JSON shape of a schedule."
  @spec render(Schedule.t()) :: map()
  def render(%Schedule{} = s),
    do:
      Map.take(s, [
        :script_id,
        :script,
        :name,
        :cron,
        :timezone,
        :enabled,
        :catch_up,
        :next_run_at,
        :last_run_at
      ])
end
