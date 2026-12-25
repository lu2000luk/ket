defmodule Ket.Peering.Jobs.Pair do
  @moduledoc """
  Polls a pairing this instance started every `KET_PEERING_POLL_S` until the other admin decides or the request
  expires (`Ket.Peering.Peers.poll/1`, 21 §8.3).
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 20,
    unique: [period: :infinity, states: :incomplete, keys: [:id]]

  alias Ket.Peering.{Instance, Peers}

  # the crash backoff must not outgrow the poll interval by much
  @impl Oban.Worker
  def backoff(_job), do: 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}) do
    case Peers.poll(id) do
      :pending -> {:snooze, Instance.setting(:peering_poll_s)}
      :done -> :ok
    end
  end
end
