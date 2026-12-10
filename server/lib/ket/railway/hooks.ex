defmodule Ket.Railway.Hooks do
  @moduledoc """
  The Railway hook families (27 §18.2, R-36 role trigger, #565), fired after the change is saved and never on the
  metrics path:

    * `railway.deployChanged`: fired by `Ket.Railway.Deploys` (#573: the project webhook, and the instances
      stream of `Ket.Railway.Poller` as its fallback), once per deployment and status;
    * `railway.replicasChanged`: a replica of a tracked service appeared, changed status or was retired
      (`Ket.Railway.Monitors.sync_replicas/5`); for Ket's own service also `joined` / `left` the BEAM cluster
      (the cluster strategy of #569 calls `replicas_changed/4` with those changes);
    * `railway.scaleApplied`: a scale change finished (`done`, `failed`, `rolled_back`), manual or autoscale; the
      scale path of #571 calls `scale_applied/3`.

  Both ids run off the caller's process, as `Ket.Krm.Hooks` does: the plain id (handlers inline, fail mode `log`)
  and `.background`. Nothing is dispatched when the env has no handler of either. Every ctx carries `service`
  (`id`, `name`, `project`, `environment`, `own`).
  """
  require Logger

  alias Ket.Scripts.Dispatch

  @families ~w(railway.deployChanged railway.replicasChanged railway.scaleApplied)
  @replica_changes ~w(appeared status retired joined left)

  @doc "The family ids."
  def families, do: @families

  @doc "The `change` values of `railway.replicasChanged`."
  def replica_changes, do: @replica_changes

  @doc """
  A replica changed (`change` one of `replica_changes/0`): `replica` is `%{id, region, status, deployment_id,
  monitor, node, clustered}`, `previous` the earlier status (for `status`).
  """
  @spec replicas_changed(String.t() | nil, map(), map(), String.t(), String.t() | nil) :: :ok
  def replicas_changed(env_id, svc, replica, change, previous \\ nil)
      when change in @replica_changes do
    fire(
      env_id,
      "railway.replicasChanged",
      "#{svc.id}:replica:#{replica[:id]}:#{change}:#{replica[:status]}",
      fn ->
        %{
          "service" => service(svc),
          "change" => change,
          "previous" => previous,
          "replica" => %{
            "id" => replica[:id],
            "service" => svc[:name],
            "region" => replica[:region],
            "deploymentId" => replica[:deployment_id],
            "status" => replica[:status],
            "node" => replica[:node],
            "clustered" => replica[:clustered],
            "monitor" => replica[:monitor]
          }
        }
      end
    )
  end

  @doc """
  A scale change finished: `change` is `%{id, state, before, after, error}` (`state` `done`, `failed` or
  `rolled_back`), `source` `manual` or `autoscale`.
  """
  @spec scale_applied(String.t() | nil, map(), map(), String.t()) :: :ok
  def scale_applied(env_id, svc, change, source \\ "manual") do
    fire(env_id, "railway.scaleApplied", "#{svc.id}:scale:#{change[:id]}:#{change[:state]}", fn ->
      %{
        "service" => service(svc),
        "source" => source,
        "change" => %{
          "id" => change[:id],
          "state" => change[:state],
          "before" => change[:before] || %{},
          "after" => change[:after] || %{},
          "error" => change[:error]
        }
      }
    end)
  end

  defp service(svc),
    do: %{
      "id" => svc.id,
      "name" => svc[:name],
      "project" => svc[:project],
      "environment" => svc[:environment],
      "own" => svc[:own] == true
    }

  defp fire(nil, _family, _trigger, _ctx_fun), do: :ok

  defp fire(env_id, family, trigger, ctx_fun) do
    if Dispatch.handlers(env_id, family) != [] or
         Dispatch.handlers(env_id, family <> ".background") != [] do
      ctx = Map.put(ctx_fun.(), "user", nil)
      trigger = "#{trigger}:#{System.os_time(:millisecond)}"

      Task.start(fn ->
        run(env_id, family, ctx, trigger_id: trigger, inline: true)
        run(env_id, family <> ".background", ctx, trigger_id: trigger)
      end)
    end

    :ok
  rescue
    # a hook never fails the poll or the change it reports (the registry does not run on every node role)
    e ->
      Logger.warning("railway hooks: #{family} not dispatched: #{Exception.message(e)}")
      :ok
  end

  defp run(env_id, id, ctx, opts) do
    Dispatch.run(env_id, id, fn -> ctx end, opts)
  rescue
    e -> Logger.warning("railway hooks: #{id} failed: #{Exception.message(e)}")
  end
end
