defmodule Ket.Cluster do
  @moduledoc """
  Role membership (01 §7.1): one `:pg` scope on every node, a group `{:ket_role, role}` per role.
  `members/1` is an ETS read (pg keeps its groups in ETS), so request paths may call it.
  The libcluster topology (`KET_CLUSTER_STRATEGY`) arrives with the deploy step; until then nodes are connected by
  whoever starts them (tests, `Node.connect/1`). Owner routing lives in `Ket.Shard` (01 §7.2 names it
  `Ket.Cluster.call/4`; the ring is the shard's, so the helper is too).
  """
  use Boundary, deps: [], exports: []

  @scope __MODULE__

  @doc "The pg scope, started once per node by the application."
  def child_spec(_), do: %{id: __MODULE__, start: {:pg, :start_link, [@scope]}}

  def join(role, pid \\ self()), do: :pg.join(@scope, {:ket_role, role}, pid)
  def leave(role, pid \\ self()), do: :pg.leave(@scope, {:ket_role, role}, pid)

  @doc "Joins `pid` to the cluster-wide group `group` (any term but `{:ket_role, _}`), e.g. a scratch run (03 §22)."
  def join_group(group, pid \\ self()), do: :pg.join(@scope, group, pid)
  def leave_group(group, pid \\ self()), do: :pg.leave(@scope, group, pid)

  @doc "The pids of group `group` on every node (an ETS read)."
  @spec group(term()) :: [pid()]
  def group(group), do: :pg.get_members(@scope, group)

  @doc "Monitors the role group: `{ref, pids}`, then `{ref, :join | :leave, group, pids}` messages."
  def monitor(role), do: :pg.monitor(@scope, {:ket_role, role})

  @doc "Sorted nodes with a member in the role group."
  @spec members(atom()) :: [node()]
  def members(role) do
    @scope
    |> :pg.get_members({:ket_role, role})
    |> Enum.map(&node/1)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
