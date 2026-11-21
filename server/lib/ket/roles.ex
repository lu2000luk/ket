defmodule Ket.Roles do
  @moduledoc """
  One supervision subtree per `KET_ROLES` role. Later steps add children to `children/1`.
  """
  use Boundary, deps: [Ket.Flags, Ket.Shard, Ket.Scripts, Ket.Ingest, Ket.UserKV], exports: []

  alias Ket.Ingest.{Geo, UA, WAL}
  alias Ket.Scripts.{Dispatch, Runtime}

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

  # the UA cache owner and the GeoIP loaders before the tables and WAL (02 §6.1)
  defp children(:edge),
    do:
      [UA | Geo.children()] ++
        [Ket.Ingest.Tables, Ket.Ingest.Warnings, Ket.Flags.StreamHub | WAL.children()]

  # UserKV keys persist per key, every other shard key in `shard_state` (Ket.UserKV.Store delegates)
  defp children(:state),
    do: [{Ket.Shard, store: {Ket.UserKV.Store, []}}, Ket.UserKV.Sweeper]

  defp children(:scripts) do
    boot = Application.get_env(:ket, :boot, [])
    if Runtime.enabled?(), do: [{Runtime, boot}, {Dispatch, boot}], else: []
  end

  defp children(_role), do: []
end
