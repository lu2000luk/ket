defmodule Ket.Cluster do
  @moduledoc """
  Role membership (01 §7.1): one `:pg` scope on every node, a group `{:ket_role, role}` per role.
  `members/1` is an ETS read (pg keeps its groups in ETS), so request paths may call it.
  Nodes find each other through libcluster (`KET_CLUSTER_STRATEGY`, `topologies/1`): `gossip` (multicast, compose
  multi-node), `k8s_dns` (`Cluster.Strategy.Kubernetes.DNS` on the headless service named by `KET_CLUSTER_QUERY`,
  the Helm chart), `epmd` (the comma-separated node names in `KET_CLUSTER_QUERY`), or `none` (tests and single
  nodes: whoever starts them connects them). A joining node on a release more than one minor apart is
  disconnected (`Ket.Cluster.Skew`, 08 §6). Owner routing lives in `Ket.Shard` (01 §7.2 names it
  `Ket.Cluster.call/4`; the ring is the shard's, so the helper is too). `Ket.Cluster.Drain` is the SIGTERM drain.
  The Railway strategy (`Ket.Cluster.Railway`, 27 §12) is a later step and plugs into `topologies/1`.
  """
  use Boundary, deps: [], exports: [Drain, Skew]

  @scope __MODULE__

  @doc "The pg scope, started once per node by the application."
  def child_spec(_), do: %{id: __MODULE__, start: {:pg, :start_link, [@scope]}}

  @doc "The pg scope, the skew guard and, on a distributed node with a strategy, the libcluster supervisor."
  @spec child_specs(keyword()) :: [Supervisor.child_spec() | module() | {module(), term()}]
  def child_specs(boot) do
    libcluster =
      case topologies(boot) do
        [] -> []
        t -> [{Cluster.Supervisor, [t, [name: Ket.Cluster.Supervisor]]}]
      end

    [__MODULE__, Ket.Cluster.Skew] ++ libcluster
  end

  @doc "The libcluster topologies of `KET_CLUSTER_STRATEGY` (empty for `none` or a node without distribution)."
  @spec topologies(keyword(), boolean()) :: keyword()
  def topologies(boot, alive? \\ Node.alive?()) do
    query = boot[:cluster_query]

    case {alive?, boot[:cluster_strategy] || :none} do
      {false, _} ->
        []

      {_, :none} ->
        []

      {_, :gossip} ->
        [ket: [strategy: Cluster.Strategy.Gossip, config: [secret: to_string(Node.get_cookie())]]]

      {_, :k8s_dns} ->
        [
          ket: [
            strategy: Cluster.Strategy.Kubernetes.DNS,
            config: [service: query || "ket-headless", application_name: node_basename()]
          ]
        ]

      {_, :epmd} ->
        [ket: [strategy: Cluster.Strategy.Epmd, config: [hosts: hosts(query)]]]
    end
  end

  # operator config, a bounded list of node names
  # sobelow_skip ["DOS.StringToAtom"]
  defp hosts(nil), do: []

  defp hosts(query),
    do:
      for(
        h <- String.split(query, ",", trim: true),
        h = String.trim(h),
        h != "",
        do: String.to_atom(h)
      )

  defp node_basename, do: node() |> to_string() |> String.split("@") |> hd()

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
