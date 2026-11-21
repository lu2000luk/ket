defmodule KetWeb.PathDispatch do
  @moduledoc """
  The public listener's first plug (01 §2.3, OD-86): routes by path prefix before any session, CSRF or parser plug.

  `/i/ /f/ /c/ /ofrep/` go to `KetWeb.Edge.Router`; `/ai/` and everything else answer a 404 `Ket.Error` until
  `KetWeb.AI.Router` and `KetWeb.Endpoint` exist. Extend `call/2`: a prefix whose role does not run on this
  node answers `misdirected_request` (421, a load balancer misconfiguration) from there.
  """
  @behaviour Plug

  alias Ket.Error
  alias KetWeb.{Edge.Router, Problem}

  @edge ~w(i f c ofrep)

  @doc "Bandit child spec for the public listener (02 §6.2 acceptor and connection counts)."
  def child_spec(port) do
    Supervisor.child_spec(
      {Bandit,
       plug: __MODULE__,
       port: port,
       ip: :any,
       thousand_island_options: [num_acceptors: 256, num_connections: 16_384]},
      id: __MODULE__
    )
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{path_info: [prefix | _]} = conn, _opts) when prefix in @edge,
    do: Router.call(conn, Router.init([]))

  def call(conn, _opts),
    do: Problem.send(conn, Error.new(:not_found, "no such route"))
end
