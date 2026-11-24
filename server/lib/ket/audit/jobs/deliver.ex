defmodule Ket.Audit.Jobs.Deliver do
  @moduledoc "Streams new audit entries to the enabled audit sinks (06 §5.9, `Ket.Audit.Sinks`), every minute."
  use Oban.Worker, queue: :webhooks, max_attempts: 1, unique: [period: 55]

  alias Ket.Audit.Sinks

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Sinks.deliver_all()
    :ok
  end
end
