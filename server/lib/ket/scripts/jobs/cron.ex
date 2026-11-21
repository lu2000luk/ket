defmodule Ket.Scripts.Jobs.Cron do
  @moduledoc """
  One occurrence of a script's cron schedule (03 §6.2 `schedules.cron:<name>`, §10.1), inserted by
  `Ket.Scripts.Schedules` (the minute tick, or `script_schedules.run`), unique on its `schedule_key` (`"key"`) in
  every state for a day, so no occurrence fires twice. It runs that script's handlers of `schedules.cron:<name>`
  and `schedules.cron.background:<name>` with `Ket.Scripts.Dispatch.run_job/4`: ctx
  `{user: null, schedule: {name, cron, scheduledAt}, invocation: {attempt}}`, `ctx.invocation.idempotencyKey` is
  the schedule key (03 §10.2). A failed handler fails the job: the 03 §10.2 backoff, 5 attempts, then the dead
  letter (`Ket.Scripts.DeadLetters`, telemetry `[:ket, :scripts, :dead_letter]`). A schedule whose handler is gone
  by then completes without running anything.
  """
  use Oban.Worker,
    queue: :scripts,
    max_attempts: 5,
    unique: [keys: [:key], period: 86_400, states: :all]

  alias Ket.Scripts.Dispatch

  # the family max (15 min) plus the 03 §10.2 slack
  @timeout_ms 900_000 + 5_000

  @impl true
  def timeout(_job), do: @timeout_ms

  @impl true
  def backoff(%Oban.Job{attempt: n}),
    do: min(trunc(:math.pow(2, n) * 5), 3_600) + :rand.uniform(5)

  @impl true
  def perform(%Oban.Job{args: a} = job) do
    ctx = fn ->
      %{
        user: nil,
        schedule: %{name: a["name"], cron: a["cron"], scheduledAt: a["at"]},
        invocation: %{attempt: job.attempt}
      }
    end

    case Dispatch.run_job(a["env"], a["hook"], ctx,
           trigger_id: a["key"],
           idempotency_key: a["key"],
           script: a["script"]
         ) do
      {:error, e} ->
        if job.attempt >= job.max_attempts,
          do:
            :telemetry.execute([:ket, :scripts, :dead_letter], %{count: 1}, %{
              job_id: job.id,
              env_id: a["env"],
              hook: a["hook"]
            })

        {:error, e}

      _none_or_ok ->
        :ok
    end
  end
end
