defmodule Ket.Integrations.Jobs.Annotate do
  @moduledoc """
  One annotation for one `annotation_sink` install (12 §7.4), inserted by `Ket.Integrations.Annotations`: hands it
  to the kind's `annotate/3` (`Ket.Integrations.perform_annotate/1`). A failure retries with backoff, 8 attempts;
  the change that caused it never waits for it.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 8

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Ket.Integrations.perform_annotate(args)
end
