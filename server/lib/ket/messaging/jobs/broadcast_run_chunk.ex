defmodule Ket.Messaging.Jobs.BroadcastRunChunk do
  @moduledoc """
  Sends one chunk (≤ 1000 recipients) of a broadcast run through the send pipeline (22 §7.2, queue `messaging`,
  `Ket.Messaging.Broadcasts.Runs.chunk/1`). Unique per `(run_id, phase, epoch, seq)`; each send's idempotency key
  is `sha256(bcr.usr.channel)`, so a re-run (a retry, or a node that died mid-chunk) sends nothing twice. A paused
  run snoozes it.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 10,
    unique: [
      keys: [:run_id, :phase, :epoch, :seq],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  alias Ket.Messaging.Broadcasts.Runs

  @impl Oban.Worker
  def timeout(_job), do: 300_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Runs.chunk(args)
end
