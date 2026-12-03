defmodule Ket.Integrations.Jobs.Receive do
  @moduledoc """
  One verified request to an integration's inbound endpoint (12 §2.1), inserted by the edge before its 202 with
  the args of `Ket.Webhooks.receive_incoming/4` plus `int`: hands it to the kind's `receive/3`
  (`Ket.Integrations.perform_receive/1`). A failed handoff retries with backoff, 5 attempts.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 5

  @doc "Inserts the job; with a `dedupe` key, a second request within `period` seconds is acknowledged and dropped."
  @spec enqueue(map(), pos_integer() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(args, nil), do: args |> new() |> Oban.insert()

  def enqueue(args, period),
    do:
      args
      |> new(unique: [keys: [:dedupe], period: period, states: :successful])
      |> Oban.insert()

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Ket.Integrations.perform_receive(args)
end
