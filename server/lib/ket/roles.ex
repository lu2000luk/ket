defmodule Ket.Roles do
  @moduledoc """
  One supervision subtree per `KET_ROLES` role. Later steps add children to `children/1`.
  """
  use Boundary, deps: [], exports: []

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

  # No role has children yet.
  defp children(_role), do: []
end
