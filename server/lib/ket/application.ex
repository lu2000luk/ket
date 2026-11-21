defmodule Ket.Application do
  @moduledoc false
  use Application
  use Boundary, deps: [Ket.Roles]

  @impl true
  def start(_type, _args) do
    roles = :ket |> Application.get_env(:boot, []) |> Keyword.fetch!(:roles)

    Supervisor.start_link(Ket.Roles.child_specs(roles),
      strategy: :one_for_one,
      name: Ket.Supervisor
    )
  end
end
