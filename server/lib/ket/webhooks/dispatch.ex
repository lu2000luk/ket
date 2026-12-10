defmodule Ket.Webhooks.Dispatch do
  @moduledoc """
  Fans one event out to its subscribed endpoints: a delivery row and a Deliver job each (`Ket.Webhooks`). An
  environment event (`env_id` in the args) reaches the env's and the org's endpoints, an org event (`org_id`) the
  org-level endpoints only.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 20

  alias Ket.{Repo, Tenancy, Webhooks}

  @impl true
  def perform(%Oban.Job{args: %{"type" => _, "env_id" => env_id} = args}) do
    with %{} = env <- Tenancy.get_environment(env_id),
         %{} = project <- Tenancy.get_project(env.project_id) do
      ids = %{org_id: project.org_id, project_id: project.id, env_id: env.id}
      dispatch(args, project.org_id, env.id, ids, %{object: args["object"]})
    end

    # a deleted environment has nobody to tell
    :ok
  end

  def perform(%Oban.Job{args: %{"type" => _, "org_id" => org_id} = args}) do
    data = %{object: args["object"]}
    data = if args["changes"], do: Map.put(data, :changes, args["changes"]), else: data
    dispatch(args, org_id, nil, %{org_id: org_id, project_id: nil, env_id: nil}, data)
    :ok
  end

  defp dispatch(%{"type" => type} = args, org_id, env_id, ids, data) do
    envelope = Webhooks.envelope(type, args["created_at"], ids, args["actor"], data)
    endpoints = Webhooks.subscribed(org_id, env_id, type)

    rid = args["request_id"]

    {:ok, :ok} =
      Repo.transact_write(fn -> fan_out(endpoints, args["event_id"], type, {envelope, rid}) end)

    # the internal event bus: event alert rules listen here (12 §4.2, `Ket.AlertRules.on_event/1`);
    # emitted only after the fan-out committed, so a retried job does not count the event twice
    :telemetry.execute(
      [:ket, :webhooks, :event],
      %{count: 1},
      Map.merge(ids, %{
        type: type,
        object: data.object,
        # the same on every retry of this job: automatic annotations key on it (`Ket.Annotations.Auto`)
        event_id: args["event_id"],
        created_at: args["created_at"]
      })
    )
  end

  defp fan_out(endpoints, event_id, type, {envelope, rid}) do
    for e <- endpoints, do: {:ok, _} = Webhooks.create_delivery(e, event_id, type, envelope, rid)
    {:ok, :ok}
  end
end
