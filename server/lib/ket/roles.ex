defmodule Ket.Roles do
  @moduledoc """
  One supervision subtree per `KET_ROLES` role. Later steps add children to `children/1`.
  """
  use Boundary, deps: [Ket.Shard, Ket.Scripts, Ket.Ingest, Ket.UserKV], exports: []

  alias Ket.Ingest.WAL
  alias Ket.Scripts.Runtime

  @doc "Child specs for the given roles: one supervisor per role."
  def child_specs(roles) do
    for role <- roles do
      %{
        id: {:role, role},
        type: :supervisor,
        start: {Supervisor, :start_link, [children(role), [strategy: :one_for_one]]}
      }
    end
  end

  defp children(:edge), do: [Ket.Ingest.Tables | WAL.children()]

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
