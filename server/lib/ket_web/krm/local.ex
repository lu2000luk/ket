defmodule KetWeb.Krm.Local do
  @moduledoc """
  The plug of the self-monitor's local socket (26 §10.1, `Ket.Krm.Local`): the KRM agent API routes of
  `KetWeb.Krm` under `/krm/v1/*`, without a token. The socket file is mode 0600 in Ket's data directory; every
  request acts as this node's self-monitor (`opts` is its auth).
  """
  @behaviour Plug

  alias Ket.Error
  alias KetWeb.Problem

  @impl true
  def init(auth), do: auth

  @impl true
  def call(%Plug.Conn{path_info: ["krm", "v1" | rest]} = conn, auth),
    do: KetWeb.Krm.call_local(conn, rest, auth)

  def call(conn, _auth), do: Problem.send(conn, Error.new(:not_found, "no such KRM route"))
end
