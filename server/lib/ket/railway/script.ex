defmodule Ket.Railway.Script do
  @moduledoc """
  The bridge handlers of `utils.railway` (27 §18.1, #565), capability `railway: "read"`: `railway.status` and
  `railway.replicas` of the invocation's env, and `scale.get` / `scale.preview` over `Ket.Railway.Scale` (#571);
  `scale.apply` needs `railway: "admin"`, refuses a layout with warnings and audits as the script. They read `Ket.Railway` directly because its Ops are instance-level
  (`instance:admin`), which a script actor never holds; the trusted-admin model (R-46) makes the read safe, and
  the token is never part of an answer. `Ket.Scripts.Bridge.Catalog` names this module at run time (the Scripts
  boundary cannot depend on this one: Railway fires hooks through it).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Error
  alias Ket.Krm.Monitor
  alias Ket.Railway.{Env, Monitors, Scale}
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

  @doc "`utils.railway.scale.get({service})`: the service's replicas per region and the plan maximum."
  @spec scale_get(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def scale_get(_call, args) do
    with {:ok, t} <- target(args, false),
         {:ok, st} <- Scale.read(t) do
      v = Scale.view(t, st)
      {:ok, %{"layout" => v.layout, "max" => v.max_replicas}}
    end
  end

  @doc "`utils.railway.scale.preview(layout, {service})`: the refusals and warnings, as their messages."
  @spec scale_preview(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def scale_preview(_call, args) do
    with {:ok, t} <- target(args, false),
         {:ok, p} <- Scale.preview(t, args["layout"]) do
      {:ok,
       %{
         "ok" => p.ok,
         "refusals" => Enum.map(p.refusals, & &1.message),
         "warnings" => Enum.map(p.warnings, & &1.message)
       }}
    end
  end

  @doc """
  `utils.railway.scale.apply(layout, {service, reason})`: stores the change (the watch job applies it), audited
  with the script as actor. A layout with warnings is refused (the dashboard and `railway_scale.apply` confirm them).
  """
  @spec scale_apply(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def scale_apply(call, args) do
    reason = if is_binary(args["reason"]), do: String.slice(args["reason"], 0, 500)

    with {:ok, t} <- target(args, true),
         {:ok, c} <-
           Scale.apply_layout(t, args["layout"], %{
             actor: "script:#{call[:scv_id]}",
             reason: reason
           }) do
      Ket.Audit.record(%{
        org_id: call.org_id,
        actor_kind: "script",
        actor_id: to_string(call[:scv_id]),
        op: "railway_scale.apply",
        resource_type: "railway_scale",
        resource_id: c.id,
        changes: %{layout: [c.before, c.after], reason: [nil, reason]}
      })

      {:ok,
       %{
         "id" => c.id,
         "state" => to_string(c.state),
         "before" => c.before,
         "after" => c.after,
         "error" => c.error
       }}
    end
  end

  defp target(%{"service" => s}, write?) when is_binary(s) and byte_size(s) in 1..64,
    do: Ket.Railway.service_target(s, write?)

  defp target(%{"service" => s}, _write?) when s != nil,
    do: {:error, Error.new(:invalid_input, "service is a Railway service id")}

  defp target(_args, write?), do: Ket.Railway.service_target(nil, write?)

  defp replica_monitors(env_id) do
    from(m in Monitor,
      where: m.env_id == ^env_id and m.platform == "railway" and m.state != "retired",
      order_by: m.name
    )
    |> Repo.all()
    |> Enum.filter(&(Monitors.kind(&1) == "replica"))
  end
end
