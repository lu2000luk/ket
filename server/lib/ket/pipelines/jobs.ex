defmodule Ket.Pipelines.Jobs.Schedule do
  @moduledoc "Cron: creates the due export runs (`Ket.Pipelines.schedule/1`)."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 240]

  @impl true
  def perform(_job), do: Ket.Pipelines.schedule()
end

defmodule Ket.Pipelines.Jobs.Export do
  @moduledoc "One export run (`Ket.Pipelines.perform/3`). Args: `run_id` only, never credentials."
  use Oban.Worker,
    queue: :exports,
    max_attempts: 8,
    unique: [period: :infinity, keys: [:run_id], states: :incomplete]

  # 1 min, 2, 4, ... capped at 6 h (about 10 h over all attempts)
  @impl true
  def backoff(%Oban.Job{attempt: attempt}), do: min(60 * Integer.pow(2, attempt - 1), 21_600)

  @impl true
  def timeout(_job), do: :timer.hours(2)

  @impl true
  def perform(%Oban.Job{args: %{"run_id" => id}} = job),
    do: Ket.Pipelines.perform(id, job.attempt, job.max_attempts)
end

defmodule Ket.Pipelines.Jobs.Adhoc do
  @moduledoc "One ad-hoc export (`Ket.Pipelines.perform_adhoc/3`). Args: the export id only."
  use Oban.Worker,
    queue: :exports,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:id], states: :incomplete]

  @impl true
  def backoff(%Oban.Job{attempt: attempt}), do: 30 * attempt

  @impl true
  def timeout(_job), do: :timer.minutes(35)

  @impl true
  def perform(%Oban.Job{args: %{"id" => id}} = job),
    do: Ket.Pipelines.perform_adhoc(id, job.attempt, job.max_attempts)
end

defmodule Ket.Pipelines.Jobs.Expire do
  @moduledoc "Cron (hourly): deletes ad-hoc export files past their keep time (`Ket.Pipelines.expire/1`)."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_000]

  @impl true
  def perform(_job), do: Ket.Pipelines.expire()
end
