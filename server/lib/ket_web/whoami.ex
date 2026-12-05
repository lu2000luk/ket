defmodule KetWeb.Whoami do
  @moduledoc """
  `GET /_ket/whoami` (12 §3.4): how this request reached Ket, so an operator can check a CDN or reverse proxy setup
  without reading logs: the socket peer, whether it was trusted and by which preset, the header that gave the
  client address, the client IP, the forwarded scheme and the CDN geo fields. Needs any member session or API key
  (a Bearer key of any kind with the `rest` surface, or the dashboard cookie); never cached.
  """
  import Plug.Conn

  alias Ket.{Error, Keys}
  alias KetWeb.{EventsTail, Problem, Session}
  alias KetWeb.Plugs.ClientIP

  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(conn) do
    case authenticate(conn) do
      :ok ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, Jason.encode!(Ket.Proxy.describe(ClientIP.result(conn))))

      {:error, %Error{code: :unauthenticated} = e} ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> Problem.send(e)

      {:error, %Error{} = e} ->
        Problem.send(conn, e)
    end
  end

  defp authenticate(conn) do
    case EventsTail.bearer(conn) do
      token when is_binary(token) ->
        case Keys.authenticate(token, "rest", ClientIP.ip(conn)) do
          {:ok, _actor} -> :ok
          _ -> {:error, Error.new(:unauthenticated, "invalid, expired or revoked credentials")}
        end

      nil ->
        case Session.rest_actor(conn) do
          {:ok, _actor, _token} ->
            :ok

          {:error, %Error{}} = err ->
            err

          :none ->
            {:error,
             Error.new(:unauthenticated, "missing credentials: a session or a Bearer key")}
        end
    end
  end
end
