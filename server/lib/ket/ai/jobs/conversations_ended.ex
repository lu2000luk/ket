defmodule Ket.AI.Jobs.ConversationsEnded do
  @moduledoc """
  `ai.conversation.ended` (03 §6.2, 04 §9): every 5 minutes, conversations idle for `conversation_idle_ms` (30 min)
  are marked ended and the hook runs for those of envs that handle it (`Ket.AI.Conversations.end_idle/1`); then
  conversations ended past the retention are deleted (`Ket.AI.Conversations.purge/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 240]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _n} = Ket.AI.Conversations.end_idle()
    {:ok, _n} = Ket.AI.Conversations.purge()
    :ok
  end
end
