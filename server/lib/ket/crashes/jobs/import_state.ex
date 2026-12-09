defmodule Ket.Crashes.Jobs.ImportState do
  @moduledoc """
  The Ket side of an imported Sentry/GlitchTip issue (12 §10.2, `Ket.Crashes.Imports.apply_state/1`): links the
  source issue and sets its status. The pipeline creates the Ket issue a moment after the first import, so a missing
  issue snoozes 30 s, at most 20 times.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 20

  alias Ket.Crashes.Imports

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Imports.apply_state(args) do
      :ok -> :ok
      :missing -> {:snooze, 30}
    end
  end
end
