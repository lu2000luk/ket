defmodule Ket.Crashes.Jobs.ImportWriteBack do
  @moduledoc """
  Ket → Sentry/GlitchTip issue status (12 §10.2, `Ket.Crashes.Imports.write_back/1`): `PUT …/issues/{id}/` when the
  install has `write_back`. Retried with backoff, 5 attempts.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 5

  alias Ket.Crashes.Imports

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Imports.write_back(args)
end
