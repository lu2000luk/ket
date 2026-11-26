defmodule Ket.Ops.Reports.Jobs.Tick do
  @moduledoc """
  The per-minute report scheduler (02 §10.9): `Ket.Ops.Reports.Runner.tick/1` claims the reports whose
  `next_run_at` has passed and queues their runs. One tick at a time.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 50]

  alias Ket.Ops.Reports.Runner

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Runner.tick(DateTime.utc_now())
    :ok
  end
end

defmodule Ket.Ops.Reports.Jobs.Run do
  @moduledoc """
  One report run (`run_id`) on the `rollups` queue, where report runs wait behind the env CH semaphore while
  dashboard reads keep priority (02 §10.9). Not retried: a failed run stays failed and the next occurrence runs.
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:run_id], states: :incomplete]

  alias Ket.Insights.ReportRun
  alias Ket.Ops.Reports.Runner

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => id}}) do
    case ReportRun.fetch(id) do
      %ReportRun{status: "running"} = run ->
        case Runner.run(run) do
          {:ok, _} -> :ok
          {:error, e} -> {:error, e.message}
        end

      _ ->
        {:cancel, "the run is gone or finished"}
    end
  end
end
