defmodule KetWeb.Edge.Redirect do
  @moduledoc """
  The growth redirects (05 §14.1-§14.2): `GET /r/<code>` (a referral share link) and `GET /l/<slug>` (a tracked
  link) answer `302` to the destination, or a `404` problem for an unknown, paused, archived or expired one. The
  lookup is cached per node (no app-DB call after the first hit). After the response, the click
  (`$referral_click` / `$link_click`) is recorded by `Ket.Growth.Redirects.click/2`. A self-hosted redirector gets
  the same through the `redirects.resolve` Op.
  """
  import Plug.Conn

  alias Ket.Growth.Redirects
  alias KetWeb.Plugs.ClientIP

  @doc "`GET /r/<code>`."
  def referral(conn, code), do: go(conn, :referral, code, "no such referral code")

  @doc "`GET /l/<slug>`."
  def link(conn, slug), do: go(conn, :link, slug, "no such link")

  defp go(conn, kind, key, missing) do
    case Redirects.resolve(kind, key) do
      {:ok, hit} ->
        sent =
          conn
          |> put_resp_header("location", hit.location)
          |> put_resp_header("cache-control", "private, no-store")
          |> put_resp_header("referrer-policy", "no-referrer-when-downgrade")
          |> send_resp(302, "")

        # after the response: a lost click never fails the redirect
        Redirects.click(hit, %{
          ip: ClientIP.ip(conn),
          user_agent: header(conn, "user-agent"),
          host: conn.host,
          referrer: header(conn, "referer")
        })

        sent

      :error ->
        KetWeb.Problem.send(conn, Ket.Error.new(:not_found, missing))
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
