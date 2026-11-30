defmodule Ket.Roles.Member do
  @moduledoc """
  Joins this node to its role's `Ket.Cluster` group while the role's subtree runs, for the roles no worker of theirs
  joins: `api`, `query`, `ai` and `jobs` (`edge`, `scripts` and `state` join from the process that serves them:
  `Ket.Ingest.Tables`, `Ket.Scripts.Dispatch`, `Ket.Shard.Member`). Without it those roles read "not running" in
  `admin.status` on a node that runs them, and the per-node shares that divide by `Ket.Cluster.members/1` count 0.
  pg drops the membership when the process exits, so a role that gave up leaves the group.
  """
  use GenServer

  def start_link(role), do: GenServer.start_link(__MODULE__, role)

  @impl true
  def init(role) do
    :ok = Ket.Cluster.join(role)
    {:ok, role}
  end
end
