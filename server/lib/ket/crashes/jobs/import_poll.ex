defmodule Ket.Crashes.Jobs.ImportPoll do
  @moduledoc """
  The 2-minute poll of Sentry and GlitchTip installs (12 §10.2): a `sync` run (`Ket.Integrations.start_run/5`) for
  every enabled environment install with `poll` on and no import run in progress.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 1

  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.Imports
  alias Ket.Integrations.Integration

  @doc false
  def cron, do: {"*/2 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    installs =
      Ket.Repo.all(
        from i in Integration,
          where:
            i.kind in ^Imports.kinds() and i.enabled and is_nil(i.deleted_at) and
              not is_nil(i.env_id)
      )

    for i <- installs, i.config["poll"] != false do
      target = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}
      Ket.Integrations.start_run(target, i.id, :sync, %{"scheduled" => true}, "system")
    end

    :ok
  end
end
