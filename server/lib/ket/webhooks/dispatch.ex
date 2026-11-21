defmodule Ket.Webhooks.Dispatch do
  @moduledoc "Fans one event out to its subscribed endpoints: a delivery row and a Deliver job each (`Ket.Webhooks`)."
  use Oban.Worker, queue: :webhooks, max_attempts: 20

  alias Ket.{Repo, Tenancy, Webhooks}

  @impl true
  def perform(%Oban.Job{args: %{"type" => type, "env_id" => env_id} = args}) do
    with %{} = env <- Tenancy.get_environment(env_id),
         %{} = project <- Tenancy.get_project(env.project_id) do
      ids = %{org_id: project.org_id, project_id: project.id, env_id: env.id}
      data = %{object: args["object"]}
      envelope = Webhooks.envelope(type, args["created_at"], ids, args["actor"], data)

      endpoints = Webhooks.subscribed(project.org_id, env.id, type)
      Repo.transact_write(fn -> fan_out(endpoints, args["event_id"], type, envelope) end)
    end

    # a deleted environment has nobody to tell
    :ok
  end

  defp fan_out(endpoints, event_id, type, envelope) do
    for e <- endpoints, do: {:ok, _} = Webhooks.create_delivery(e, event_id, type, envelope)
    {:ok, :ok}
  end
end
