defmodule Ket.Messaging.Jobs.AudienceImport do
  @moduledoc """
  One audience list import (22 §4.2, queue `messaging`): parse, match and write a snapshot
  (`Ket.Messaging.AudienceLists.import/1`); snoozes while a presigned upload has not arrived. Unique per
  `import_id`. A failed import is recorded on the list and not retried (the file stays 7 days for diagnosis).
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 3,
    unique: [
      keys: [:import_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ket.Messaging.AudienceLists

  @impl Oban.Worker
  def timeout(_job), do: 1_800_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: AudienceLists.import(args)
end
