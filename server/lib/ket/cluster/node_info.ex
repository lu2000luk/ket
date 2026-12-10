defmodule Ket.Cluster.NodeInfo do
  @moduledoc """
  This node's facts in the cluster's `:pg` scope (27 §15): `replica_id`, `region` and `deployment_id` (Railway's
  `RAILWAY_REPLICA_ID`, `RAILWAY_REPLICA_REGION`, `RAILWAY_DEPLOYMENT_ID`; nil elsewhere), `roles`, `roles_source`,
  `hostname` and `started_ms` (the VM's start, for the replica match by start time, `Ket.Railway.Monitors.match/2`).
  The facts are the group name itself (`{:ket_node_info, info}`), so `all/0` maps every connected node to its replica with one ETS
  read and no call. A node that goes away leaves its group with its process.
  """
  use GenServer

  @scope Ket.Cluster

  @type info :: %{
          replica_id: String.t() | nil,
          region: String.t() | nil,
          deployment_id: String.t() | nil,
          roles: [String.t()],
          roles_source: String.t(),
          hostname: String.t(),
          started_ms: integer()
        }

  def start_link(info), do: GenServer.start_link(__MODULE__, info, name: __MODULE__)

  @doc "This node's info from the environment and `boot` (its roles)."
  @spec local(keyword(), map()) :: info()
  def local(boot, env \\ System.get_env()) do
    %{
      replica_id: val(env["RAILWAY_REPLICA_ID"]),
      region: val(env["RAILWAY_REPLICA_REGION"]),
      deployment_id: val(env["RAILWAY_DEPLOYMENT_ID"]),
      roles: Enum.map(boot[:roles] || [], &to_string/1),
      # env (KET_ROLES), region (railway.region_roles, 27 §13) or default (all)
      roles_source:
        cond do
          not is_nil(val(env["KET_ROLES"])) -> "env"
          boot[:roles_source] -> boot[:roles_source]
          true -> "default"
        end,
      hostname: hostname(),
      started_ms: System.system_time(:millisecond) - elem(:erlang.statistics(:wall_clock), 0)
    }
  end

  @doc "Every node that published its info (this one included): `%{node => info}`."
  @spec all() :: %{node() => info()}
  def all do
    for {:ket_node_info, info} = group <- :pg.which_groups(@scope),
        pid <- :pg.get_members(@scope, group),
        into: %{},
        do: {node(pid), info}
  end

  @impl true
  def init(info) do
    :ok = :pg.join(@scope, {:ket_node_info, info}, self())
    {:ok, info}
  end

  defp hostname do
    {:ok, h} = :inet.gethostname()
    to_string(h)
  end

  defp val(nil), do: nil
  defp val(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
end
