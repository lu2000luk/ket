defmodule KetWeb.Plugs.ClientIP do
  @moduledoc """
  The client address of a public-listener request (12 §3.2), run by `KetWeb.PathDispatch` before routing so every
  path gets the same answer: `conn.remote_ip` becomes the client (`Ket.Proxy.resolve/2`), the socket peer stays in
  `conn.private[:ket_peer_ip]`, a trusted `X-Forwarded-Proto`/`Forwarded proto=` sets `conn.scheme`, and the CDN geo
  fields go to `conn.assigns[:edge_geo]`. Handlers read `ip/1`, `geo/1` and `region/1`, which also work on a conn
  that did not pass the plug (tests calling a router directly): they resolve it on the spot.
  """
  @behaviour Plug

  alias Ket.Ingest.Region

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{private: %{ket_proxy: _}} = conn, _opts), do: conn

  def call(conn, _opts) do
    r = Ket.Proxy.resolve(conn.remote_ip, conn.req_headers)

    conn
    |> Plug.Conn.put_private(:ket_peer_ip, conn.remote_ip)
    |> Plug.Conn.put_private(:ket_proxy, r)
    |> Plug.Conn.assign(:edge_geo, r.geo)
    |> Map.put(:remote_ip, r.client)
    |> scheme(r.scheme)
  end

  defp scheme(conn, "https"), do: %{conn | scheme: :https}
  defp scheme(conn, "http"), do: %{conn | scheme: :http}
  defp scheme(conn, _), do: conn

  @doc "The resolution of `conn` (`Ket.Proxy.result/0`)."
  @spec result(Plug.Conn.t()) :: Ket.Proxy.result()
  def result(%Plug.Conn{private: %{ket_proxy: r}}), do: r
  def result(conn), do: Ket.Proxy.resolve(conn.remote_ip, conn.req_headers)

  @doc "The client address as text."
  @spec ip(Plug.Conn.t()) :: String.t()
  def ip(conn), do: Ket.Proxy.ntoa(result(conn).client)

  @doc "The CDN geo fields (`Ket.Proxy`), or nil."
  @spec geo(Plug.Conn.t()) :: map() | nil
  def geo(conn), do: result(conn).geo

  @doc "The consent region (`Ket.Ingest.Region.resolve/2`) of the request."
  @spec region(Plug.Conn.t()) :: String.t() | nil
  def region(conn) do
    r = result(conn)
    Region.resolve(r.geo, Ket.Proxy.ntoa(r.client))
  end
end
