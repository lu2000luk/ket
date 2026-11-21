defmodule Ket.Scripts.Jobs.WebhookReceive do
  @moduledoc """
  The `webhooks.receive:<name>` job (03 §6.2, §10.1): one per verified incoming webhook request, inserted by the edge
  (`POST /i/v1/hooks/<whk_id>`) before its 202, with the args of `Ket.Webhooks.receive_incoming/3`. It runs the
  env's handlers with `Ket.Scripts.Dispatch.run_job/4`; a failed handler fails the job, so the 03 §10.2 backoff and
  5 attempts apply, then the dead letter (`discarded`, telemetry `[:ket, :scripts, :dead_letter]`). The handler's
  `ctx.invocation.idempotencyKey` comes from the job id, so retries dedupe their bridge writes. An endpoint with a
  `handlers` list runs only those scripts' handlers. Exhausted jobs are the dead letters of
  `Ket.Scripts.DeadLetters`.

  shortcut: one job per request runs every handler, so a retry re-runs the ones that already succeeded (their writes
  dedupe by the idempotency key); split failures into one `Ket.Scripts.Jobs.Invoke` per handler with roadmap #51.
  """
  use Oban.Worker, queue: :scripts, max_attempts: 5

  alias Ket.Scripts.Dispatch

  # the family max (15 min) plus the 03 §10.2 slack
  @timeout_ms 900_000 + 5_000

  @doc "Inserts the job; with a `dedupe` key, a second request within `period` seconds is acknowledged and dropped."
  @spec enqueue(map(), pos_integer() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(args, nil), do: args |> new() |> Oban.insert()

  def enqueue(args, period),
    do:
      args
      |> new(unique: [keys: [:dedupe], period: period, states: :successful])
      |> Oban.insert()

  @impl true
  def timeout(_job), do: @timeout_ms

  @impl true
  def backoff(%Oban.Job{attempt: n}),
    do: min(trunc(:math.pow(2, n) * 5), 3_600) + :rand.uniform(5)

  @impl true
  def perform(%Oban.Job{args: a} = job) do
    ctx = fn ->
      %{
        webhook: %{
          id: a["whk"],
          name: a["name"],
          receivedAt: a["received_at"],
          headers: a["headers"],
          body: Base.decode64!(a["body_b64"]),
          verified: a["verified"]
        },
        invocation: %{attempt: job.attempt}
      }
    end

    # the endpoint's handler filter (`Ket.Webhooks.Incoming` `handlers`): only those scripts run
    filter =
      if is_list(a["handlers"]) and a["handlers"] != [], do: [script: a["handlers"]], else: []

    case Dispatch.run_job(
           a["env"],
           "webhooks.receive:" <> a["name"],
           ctx,
           [trigger_id: "job:#{job.id}"] ++ filter
         ) do
      {:error, e} ->
        if job.attempt >= job.max_attempts,
          do:
            :telemetry.execute([:ket, :scripts, :dead_letter], %{count: 1}, %{
              job_id: job.id,
              env_id: a["env"],
              hook: "webhooks.receive:" <> a["name"]
            })

        {:error, e}

      _none_or_ok ->
        :ok
    end
  end
end
