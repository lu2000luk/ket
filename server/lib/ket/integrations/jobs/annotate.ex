defmodule Ket.Integrations.Jobs.Annotate do
  @moduledoc """
  One annotation push to one `annotation_sink` install (12 §7.4, 22 §21), inserted by `Ket.Integrations.Annotations`
  (`push/1` does the work): a row (`ann`, one waiting job per row and install), the deletion of its Grafana id
  (`delete`) or a one-off `annotation`. A failure retries with backoff; the change that caused it never waits for it.
  After 8 attempts a one-off is dropped, a row's job waits and tries again hourly until Grafana took it: a `delete`
  is the only place that still knows the Grafana id.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 8

  import Ecto.Query, only: [from: 2]

  alias Ket.Integrations.Annotations

  @unique [keys: [:int, :ann, :delete], period: :infinity]
  @wait_s 3_600

  @doc "Seconds between two tries of a push that keeps failing or whose install is disabled."
  def wait_s, do: @wait_s

  @doc """
  Queues the push of a row (`args` `int`, `ann`, `env`, optional `delete`), unless one already waits: that one runs
  now.
  """
  @spec row(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def row(args) do
    with {:ok, %Oban.Job{conflict?: true, state: "scheduled"} = job} <-
           args |> new(unique: @unique ++ [states: [:available, :scheduled]]) |> Oban.insert() do
      run_now(from j in Oban.Job, where: j.id == ^job.id)
      {:ok, job}
    end
  end

  @doc "`row/1` for a row a run found out of step: a job that waits or retries keeps its time."
  @spec catch_up(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def catch_up(args) do
    args
    |> new(unique: @unique ++ [states: [:available, :scheduled, :retryable]])
    |> Oban.insert()
  end

  @doc "Runs every waiting push of install `int` now."
  @spec hurry(String.t()) :: :ok
  def hurry(int) do
    run_now(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(__MODULE__) and
            fragment("CAST(? AS TEXT) LIKE ?", j.args, ^"%\"#{int}\"%")
    )

    :ok
  end

  # not `Oban.retry_job/1`: its UPDATE joins, and the libSQL adapter drops a join's `ON`, so it retries every job
  defp run_now(jobs) do
    from(j in jobs, where: j.state in ["scheduled", "retryable"])
    |> Ket.Repo.update_all(set: [state: "available", scheduled_at: DateTime.utc_now()])
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), @wait_s)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    case Annotations.push(args) do
      {:error, _} when is_map_key(args, "ann") and job.attempt >= job.max_attempts ->
        {:snooze, @wait_s}

      result ->
        result
    end
  end
end
