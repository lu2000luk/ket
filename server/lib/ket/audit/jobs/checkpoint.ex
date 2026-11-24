defmodule Ket.Audit.Jobs.Checkpoint do
  @moduledoc """
  The daily audit checkpoint (06 §5.9, `Ket.Audit.Checkpoint`): at 00:13 UTC, for every org with audit entries
  (or the one in args `org_id`), writes the missing days up to yesterday and publishes each new root to the org's
  sinks with `publish_checkpoints`.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  alias Ket.Audit.{Checkpoint, Sinks}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"13 0 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    orgs = if args["org_id"], do: [args["org_id"]], else: Checkpoint.orgs()

    for org <- orgs, cp <- Checkpoint.run(org), do: Sinks.publish_checkpoint(cp)

    :ok
  end
end
