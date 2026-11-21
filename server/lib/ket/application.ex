defmodule Ket.Application do
  @moduledoc false
  use Application
  use Boundary, deps: []

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([], strategy: :one_for_one, name: Ket.Supervisor)
  end
end
