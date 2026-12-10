defmodule Ket.Railway.Script do
  @moduledoc """
  The bridge handlers of `utils.railway` (27 §18.1, #565), capability `railway: "read"`: `railway.status` and
  `railway.replicas` of the invocation's env. They read `Ket.Railway` directly because its Ops are instance-level
  (`instance:admin`), which a script actor never holds; the trusted-admin model (R-46) makes the read safe, and
  the token is never part of an answer. `Ket.Scripts.Bridge.Catalog` names this module at run time (the Scripts
  boundary cannot depend on this one: Railway fires hooks through it).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Error
  alias Ket.Krm.Monitor
  alias Ket.Railway.{Env, Monitors}
  alias Ket.Repo

  @doc "`utils.railway.status()`: detection, the connection and the cluster strategy."
  @spec status(map(), map()) :: {:ok, map()}
  def status(_call, _args) do
    rw = Env.current() || %{}
    s = Ket.Railway.status()
    conn = s.connection

    {:ok,
     %{
       "detected" => s.detected,
       "connected" => conn != nil,
       "project" => rw[:project_name],
       "environment" => rw[:environment_name],
       "service" => rw[:service_name],
       "region" => rw[:region],
       "strategy" => s.strategy[:effective]
     }}
  end

  @doc """
  `utils.railway.replicas({service})`: the live replicas of the tracked services in the invocation's env (`service`
  a Railway service name or id), as `RailwayReplica` (27 §18.1).
  """
  @spec replicas(map(), map()) :: {:ok, list()} | {:error, Error.t()}
  def replicas(call, args) do
    service = args["service"]

    if service == nil or (is_binary(service) and byte_size(service) in 1..200) do
      {:ok,
       for m <- replica_monitors(call.env_id),
           ref = m.platform_ref || %{},
           service in [nil, ref["service"], ref["service_id"]] do
         %{
           "id" => ref["replica_id"],
           "service" => ref["service"],
           "region" => ref["region"],
           "deploymentId" => ref["deployment_id"],
           "status" => ref["status"],
           "node" => if(m.self, do: m.name),
           "clustered" => if(ref["own"] == true, do: Monitors.clustered?(m)),
           "monitor" => m.name
         }
       end}
    else
      {:error, Error.new(:invalid_input, "service is a Railway service name or id")}
    end
  end

  defp replica_monitors(env_id) do
    from(m in Monitor,
      where: m.env_id == ^env_id and m.platform == "railway" and m.state != "retired",
      order_by: m.name
    )
    |> Repo.all()
    |> Enum.filter(&(Monitors.kind(&1) == "replica"))
  end
end
