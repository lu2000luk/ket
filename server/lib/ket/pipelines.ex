defmodule Ket.Pipelines do
  @moduledoc """
  Batch exports (02 §12.1): an environment's destinations (`Ket.Pipelines.Destination`, `whk_` ids) and their
  runs (`Ket.Pipelines.Run`, `exr_` ids), executed in ClickHouse by `Ket.Pipelines.Export`.

  Scheduling: `Ket.Pipelines.Jobs.Schedule` (cron, every 5 minutes) gives each enabled destination one run per
  window `[t, t + interval)` once `t + interval + 10 min` (the lateness) has passed. A destination's cursor
  (`next_window_at`) and the runs it creates move in one transaction, and `export_runs` is unique per
  `(destination_id, window_start)`, so every window gets exactly one run row: none skipped, none twice. A tick
  creates at most 48 runs per destination, so a destination created with a `start_at` in the past (backfill,
  at most 365 days) catches up over several ticks; windows older than two intervals run as backfill (lower Oban
  priority in the `exports` queue).

  Runs: `Ket.Pipelines.Jobs.Export` (queue `exports: 2`, args `run_id` only: credentials never pass through job
  args) re-checks the destination address against the egress guard, then writes each table. A retry reuses the
  run and its file names, and writes truncate, so it overwrites instead of duplicating; rows of a window can
  still repeat downstream when a retried ingest batch is not merged yet, and every row carries `uuid` for dedup.
  After the last attempt the run is `failed` and `retry_run/2` queues it again.

  Credentials: stored like the webhook signing secret, in plain columns until `Ket.Vault` exists (01 §13), never
  rendered, logged (`Inspect` and `redact`), audited (`sensitive_inputs`) or put in job args; ClickHouse gets
  them as bound query parameters, which `system.query_log` does not record.

  Egress: ClickHouse makes the outbound request, so the destination host passes `Ket.Egress.resolve/2` when it is
  stored and before each run: loopback, link-local and metadata always blocked, private ranges unless
  `KET_EXPORTS_ALLOW_PRIVATE_NETWORK=true`, `config :ket, Ket.Pipelines, allow_hosts: [...]` exempts exact hosts.
  shortcut: ClickHouse resolves the host again (a DNS-rebinding window between the check and its request); pin
  the address with a ClickHouse-side proxy or `remote_host_filter` when that matters for an install.

  Not yet (02 §12): Azure Blob and BigQuery destinations (BigQuery needs `Ket.Vault`), ad-hoc exports of an
  insight or SQL result (`exports.create`, needs `Ket.Storage` and presigned links), cancelling a running
  ClickHouse statement (cancel stops the run between tables).
  """
  use Boundary,
    deps: [Ket.Egress, Ket.Error, Ket.ID, Ket.Repo, Ket.Types.JSON],
    exports: [Destination, Run]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Pipelines.{Destination, Export, Run}
  alias Ket.Pipelines.Jobs

  @lateness 600
  @max_per_tick 48
  @max_backfill_days 365

  @doc "Oban queues and cron run by `Ket.Jobs` on `jobs` nodes."
  def jobs, do: [queues: [exports: 2], crontab: [{"*/5 * * * *", Jobs.Schedule}]]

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
  `tables`, `interval` (`hour` | `day`), `description`, `enabled`, `start_at` (first window; default the
  current one, at most #{@max_backfill_days} days back).
  """
  @spec create_destination(target(), map()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def create_destination(target, attrs) do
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

  @spec list_destinations(target()) :: [Destination.t()]
  def list_destinations(target),
    do: Repo.all(from d in owned(target), order_by: [d.inserted_at, d.id])

  @spec get_destination(target(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def get_destination(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Destination.__schema__(:type, :id), id),
         %Destination{} = d <- Repo.one(from d in owned(target), where: d.id == ^id) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "export destination not found")}
    end
  end

  @doc "Updates a destination; changing `kind` or `url` needs the credentials again when they change too."
  @spec update_destination(target(), String.t(), map()) ::
          {:ok, Destination.t()} | {:error, Error.t()}
  def update_destination(target, id, attrs) do
    with {:ok, d} <- get_destination(target, id),
         do: d |> Destination.changeset(attrs) |> Repo.update() |> changeset_result()
  end

  @doc "Soft-deletes the destination; its pending runs are cancelled."
  @spec delete_destination(target(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def delete_destination(target, id) do
    with {:ok, d} <- get_destination(target, id) do
      Repo.update_all(from(r in Run, where: r.destination_id == ^d.id and r.status == :pending),
        set: [status: :cancelled, updated_at: DateTime.utc_now()]
      )

      d
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), enabled: false)
      |> Repo.update()
      |> changeset_result()
    end
  end

  # the env id comes from the resolved Op target, never from the caller's input
  defp owned(%{env_id: env_id}) when is_binary(env_id),
    do: from(d in Destination, where: d.env_id == ^env_id and is_nil(d.deleted_at))

  # --- runs --------------------------------------------------------------------------------------------------------

  @doc "The newest runs of the environment, optionally of one destination (at most `limit`, capped at 100)."
  @spec list_runs(target(), String.t() | nil, pos_integer()) :: [Run.t()]
  def list_runs(%{env_id: env_id}, destination_id \\ nil, limit \\ 50) do
    q =
      from r in Run,
        where: r.env_id == ^env_id,
        order_by: [desc: r.window_start, desc: r.id],
        limit: ^min(limit, 100)

    q =
      case destination_id &&
             Ecto.Type.cast(Run.__schema__(:type, :destination_id), destination_id) do
        nil -> q
        {:ok, id} -> from r in q, where: r.destination_id == ^id
        :error -> from r in q, where: false
      end

    Repo.all(q)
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

  @doc "Cancels a pending or running run; a running one stops before its next table."
  @spec cancel_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def cancel_run(target, id) do
    with {:ok, r} <- get_run(target, id) do
      if r.status in [:pending, :running],
        do: finish(r, :cancelled, %{}),
        else: conflict("only a pending or running run can be cancelled")
    end
  end

  @doc "Queues a failed or cancelled run again (same window, same files)."
  @spec retry_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def retry_run(target, id) do
    with {:ok, r} <- get_run(target, id),
         :ok <- retryable(r) do
      {:ok, r} =
        r
        |> Ecto.Changeset.change(status: :pending, attempts: 0, error: nil, finished_at: nil)
        |> Repo.update()

      {:ok, _} = Oban.insert(Jobs.Export.new(%{run_id: r.id}, priority: priority(r)))
      {:ok, r}
    end
  end

  defp retryable(%Run{status: s} = r) when s in [:failed, :cancelled] do
    case Repo.get(Destination, r.destination_id) do
      %Destination{deleted_at: nil} -> :ok
      _ -> conflict("the destination is deleted")
    end
  end

  defp retryable(_), do: conflict("only a failed or cancelled run can be retried")

  defp priority(%Run{backfill: true}), do: 5
  defp priority(_), do: 0

  # --- scheduling --------------------------------------------------------------------------------------------------

  @doc "Creates the due runs of every enabled destination (the cron job); `now` for tests."
  @spec schedule(DateTime.t()) :: :ok
  def schedule(now \\ DateTime.utc_now()) do
    from(d in Destination, where: d.enabled and is_nil(d.deleted_at))
    |> Repo.all()
    |> Enum.each(&schedule_destination(&1, now))
  end

  defp schedule_destination(d, now) do
    step = if d.interval == :hour, do: 3_600, else: 86_400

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
    # a run cancelled since it was read is left alone
    with {1, _} <- set_if_running(run, status: :running, attempts: attempt),
         :ok <- check(d),
         {:ok, tables} <- export_tables(run, d) do
      finish(run, :succeeded, %{tables: tables})
      :ok
    else
      {0, _} ->
        :ok

      :cancelled ->
        :ok

      {:blocked, message} ->
        finish(run, :failed, %{error: message})
        {:cancel, :destination_blocked}

      {:error, reason} ->
        message = error_message(reason, d)

        if attempt >= max_attempts,
          do: finish(run, :failed, %{error: message}),
          else: set_if_running(run, status: :pending, error: message)

        {:error, message}
    end
  end

  defp check(d) do
    case Destination.check_target(d) do
      :ok -> :ok
      {:error, message} -> {:blocked, message}
    end
  end

  defp export_tables(run, d) do
    ctx = ctx(d)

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
      conn: Keyword.get(conf, :conn, Ket.CH.Batch),
      database: Keyword.get(conf, :database) || database(),
      canon_fn: Keyword.get(conf, :canon_fn, "ket_canon"),
      env: env
    }
  end

  # the database `Ket.CH.Migrator` created for `KET_CH_URL`; `ket` when the URL names none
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
  defp error_message(_reason, _d), do: "analytics store unavailable"

  defp scrub(message, d) do
    message = to_string(message)

    message =
      case Enum.reject([d.secret_access_key, d.access_key_id], &(&1 in [nil, ""])) do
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

  defp changeset_result({:ok, _} = ok), do: ok
  defp changeset_result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  defp invalid(message), do: {:error, Error.new(:invalid_input, message)}
  defp conflict(message), do: {:error, Error.new(:conflict, message)}
end
