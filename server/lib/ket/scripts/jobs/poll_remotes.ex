defmodule Ket.Scripts.Jobs.PollRemotes do
  @moduledoc """
  The linked-remote poll (03 §21.6): every minute, queues a `Ket.Scripts.Jobs.SyncRemote` for every enabled link
  whose `poll_seconds` (0 = webhook only) have passed since its last sync. Queue `default`.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 50]

  alias Ket.Git.Remotes
  alias Ket.Scripts.Jobs.SyncRemote

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    for r <- Remotes.due(DateTime.utc_now()), do: {:ok, _} = SyncRemote.enqueue(r.id, "poll")
    :ok
  end
end
