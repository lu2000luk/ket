defmodule Ket.Compliance.DeleteBatcher do
  @moduledoc """
  Coalesces the ClickHouse erasures of an environment (06 §5.6.3): mutations run one at a time per table, so
  every batched store task of the env waits in `dsr_tasks` (state `queued`) and one flush per window deletes them
  all with one statement per table (`Ket.Compliance.DSR.Store.erase/2` with every set).

  The window is durable: `join/2` marks the tasks queued and makes sure a flush job
  (`Ket.Compliance.Jobs.EraseStore` `{"env_id", "flush"}`) is scheduled at most `window_s` (default 900 s) ahead,
  one per env (Oban unique); 1,000 queued requests flush at once. A flush takes up to 1,000 requests, runs each
  store once over their sets (SweepLate re-runs separately, with `before`: the latest watermark of the batch),
  marks the tasks done with the batch id and row count (or back to queued with the error, retried by the job's
  backoff; failed after 10 attempts) and advances every request (`Ket.Compliance.DSR.advance/1`). More left: the
  next flush is queued at once.

  Concurrency: the flush jobs run in the `compliance` queue (2 per `jobs` node), which bounds concurrent DSR
  mutations (06: 4 per cluster, 2 single-node). `config :ket, Ket.Compliance.DSR, batch_window_s:, batch_max:`.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Compliance.DSR
  alias Ket.Compliance.DSR.{Registry, Task}
  alias Ket.Compliance.Jobs.EraseStore
  alias Ket.Repo

  @window_s 900
  @max 1_000
  @max_attempts 10

  @doc "Queues the batched-store tasks `stores` of request `dsr_id` (env `env_id`) for the env's next flush."
  @spec join(String.t(), String.t(), [String.t()], keyword()) :: :ok
  def join(env_id, dsr_id, stores, opts \\ []) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(t in Task, where: t.dsr_id == ^dsr_id and t.store in ^stores),
      set: [state: "queued", sweep: opts[:sweep] == true, error: nil, updated_at: now]
    )

    schedule(env_id)
  end

  @doc "Makes sure a flush of `env_id` is scheduled (at once when the batch is full)."
  @spec schedule(String.t()) :: :ok
  def schedule(env_id) do
    if Oban.whereis(Oban) != nil do
      {:ok, _} =
        %{"env_id" => env_id, "flush" => true}
        |> EraseStore.new(schedule_in: cfg(:batch_window_s, @window_s))
        |> Oban.insert()

      if queued_requests(env_id) >= cfg(:batch_max, @max) do
        {:ok, _} =
          %{"env_id" => env_id, "flush" => true, "now" => true}
          |> EraseStore.new()
          |> Oban.insert()
      end
    end

    :ok
  end

  defp queued_requests(env_id) do
    from(t in Task,
      where: t.env_id == ^env_id and t.state == "queued",
      distinct: true,
      select: t.dsr_id,
      limit: ^cfg(:batch_max, @max)
    )
    |> Repo.all()
    |> length()
  end

  @doc """
  Flushes `env_id`'s queued tasks now. Returns `{:ok, tasks_done}`, or the first store error (its tasks stay
  queued unless out of attempts).
  """
  @spec flush(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def flush(env_id, opts \\ []) do
    max = cfg(:batch_max, @max)

    dsr_ids =
      Repo.all(
        from(t in Task,
          where: t.env_id == ^env_id and t.state == "queued",
          group_by: t.dsr_id,
          order_by: t.dsr_id,
          limit: ^max,
          select: t.dsr_id
        )
      )

    tasks = Repo.all(from(t in Task, where: t.dsr_id in ^dsr_ids and t.state == "queued"))
    sets = load_sets(dsr_ids)
    batch = Ecto.UUID.generate()

    # every store runs even after one failed; the first error is the result (the job retries)
    result =
      tasks
      |> Enum.group_by(&{&1.store, &1.sweep})
      |> Enum.map(fn {{store, sweep}, ts} -> run(store, sweep, ts, sets, batch, opts) end)
      |> Enum.reduce({:ok, 0}, &merge/2)

    for id <- dsr_ids, do: DSR.advance(id)
    if length(dsr_ids) == max, do: schedule_now(env_id)
    result
  end

  defp merge({:ok, n}, {:ok, m}), do: {:ok, m + n}
  defp merge({:error, _} = e, {:ok, _}), do: e
  defp merge(_, acc), do: acc

  defp run(store, sweep, tasks, sets, batch, opts) do
    {ready, missing} = Enum.split_with(tasks, &Map.has_key?(sets, &1.dsr_id))

    case Registry.fetch(store) do
      :error ->
        finish(tasks, "skipped", nil, batch, "store no longer registered")
        {:ok, length(tasks)}

      {:ok, mod} ->
        erase(mod, sweep, Enum.map(ready, &{&1, sets[&1.dsr_id]}), batch, opts)
        |> merge(unreadable(missing))
    end
  end

  defp erase(_mod, _sweep, [], _batch, _opts), do: {:ok, 0}

  defp erase(mod, sweep, with_sets, batch, opts) do
    # one store call per value of the request option it honours (at most two per window)
    with_sets
    |> Enum.group_by(fn {_t, {_s, o}} -> retain_proof?(o) end)
    |> Enum.map(fn {retain, group} ->
      tasks = Enum.map(group, &elem(&1, 0))
      opts = Keyword.put(opts, :retain_consent_proof, retain)
      opts = if sweep, do: Keyword.put(opts, :before, max_watermark(tasks)), else: opts
      erase_group(mod, tasks, Enum.map(group, fn {_t, {s, _o}} -> s end), batch, opts)
    end)
    |> Enum.reduce({:ok, 0}, &merge/2)
  end

  defp retain_proof?(options), do: (options || %{})["retain_consent_proof"] != false

  defp erase_group(mod, tasks, sets, batch, opts) do
    case mod.erase(sets, opts) do
      {:ok, n} ->
        finish(tasks, "done", n, batch, nil)
        {:ok, length(tasks)}

      {:error, e} = err ->
        Logger.warning("ket dsr: #{mod.name()} batch failed: #{e.message}")
        retry(tasks, e.message)
        err
    end
  end

  # a subject set that could not be read (object storage, Vault): retried like a store error, failed after 10
  defp unreadable([]), do: {:ok, 0}

  defp unreadable(tasks) do
    retry(tasks, "subject set unreadable")
    {:error, Ket.Error.new(:unavailable, "subject set unreadable")}
  end

  defp max_watermark(tasks) do
    ids = tasks |> Enum.map(& &1.dsr_id) |> Enum.uniq()

    Repo.all(from(r in DSR.Request, where: r.id in ^ids, select: r.requested_at))
    |> Enum.map(&DateTime.to_unix(&1, :millisecond))
    |> Enum.max(fn -> 0 end)
  end

  defp finish(tasks, state, rows, batch, error) do
    now = DateTime.utc_now()

    for t <- tasks,
        do:
          Repo.update_all(
            from(x in Task, where: x.dsr_id == ^t.dsr_id and x.store == ^t.store),
            set: [
              state: state,
              rows_affected: rows,
              batch_id: batch,
              error: error,
              updated_at: now
            ],
            inc: [attempts: 1]
          )
  end

  defp retry(tasks, error) do
    now = DateTime.utc_now()

    for t <- tasks do
      state = if t.attempts + 1 >= @max_attempts, do: "failed", else: "queued"

      Repo.update_all(
        from(x in Task, where: x.dsr_id == ^t.dsr_id and x.store == ^t.store),
        set: [state: state, error: String.slice(error, 0, 500), updated_at: now],
        inc: [attempts: 1]
      )
    end
  end

  defp load_sets(dsr_ids) do
    for r <- Repo.all(from(r in DSR.Request, where: r.id in ^dsr_ids)),
        {:ok, s} <- [DSR.subject_set(r)],
        into: %{},
        do: {r.id, {s, r.options}}
  end

  defp schedule_now(env_id) do
    if Oban.whereis(Oban) != nil,
      do:
        {:ok, _} =
          %{"env_id" => env_id, "flush" => true, "now" => true}
          |> EraseStore.new()
          |> Oban.insert()

    :ok
  end

  defp cfg(key, default), do: Application.get_env(:ket, Ket.Compliance.DSR, [])[key] || default
end
