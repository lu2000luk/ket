defmodule Ket.Roles do
  @moduledoc """
  One supervision subtree per `KET_ROLES` role. Later steps add children to `children/1`.
  """
  use Boundary, deps: [Ket.Flags, Ket.Shard, Ket.Scripts, Ket.Ingest, Ket.UserKV], exports: []

  alias Ket.Ingest.WAL
  alias Ket.Scripts.Runtime

  @doc """
  Child specs for the given roles: one supervisor per role, `state` first so it starts before and stops after the
  roles that use the Shard. `:transient`: a role that crash-loops past its restart limit exits `:shutdown` and stays
  down (readiness `roles: :down`) instead of escalating to `Ket.Supervisor` and taking admin, Repo and the other
  roles with it.
  """
  def child_specs(roles) do
    for role <- Enum.sort_by(roles, &(&1 != :state)) do
      %{
        id: {:role, role},
        type: :supervisor,
        restart: :transient,
        start: {Supervisor, :start_link, [children(role), [strategy: :one_for_one]]}
      }
    end
  end

  defp children(:edge), do: [Ket.Ingest.Tables, Ket.Flags.StreamHub | WAL.children()]

  # UserKV keys persist per key, every other shard key in `shard_state` (Ket.UserKV.Store delegates)
  defp children(:state),
    do: [{Ket.Shard, store: {Ket.UserKV.Store, []}}, Ket.UserKV.Sweeper]

  defp children(:scripts) do
    if Runtime.enabled?(),
      do: [{Runtime, Application.get_env(:ket, :boot, [])}],
      else: []
  end

  defp children(_role), do: []
end
