defmodule KetWeb.Edge.Redirect do
  @moduledoc """
  The growth redirects (05 §14.1-§14.2): `GET /r/<code>` (a referral share link, `Ket.Growth.Referrals.resolve/1`)
  and `GET /l/<slug>` (a tracked link, `Ket.Growth.Links.resolve/1`) answer `302` to the destination, or a `404`
  problem for an unknown, paused, archived or expired one. The lookup is cached per node (no app-DB call after the
  first hit). After the response, a `$referral_click` (`code`, `program`, `referrer_usr`) or `$link_click`
  (`link`, `slug`, `utm_*`) event is appended for a cookieless daily visitor id (`Ket.Compliance.Cookieless`: IP,
  user agent and host, never stored raw), with `$referrer` when the browser sent one.
  """
  import Plug.Conn

  alias Ket.Compliance.Cookieless
  alias Ket.Growth.{Links, Referrals}
  alias KetWeb.Plugs.ClientIP

  @doc "`GET /r/<code>`."
  def referral(conn, code) do
    case Referrals.resolve(code) do
      {:ok, r} ->
        props = %{
          "code" => String.upcase(code),
          "program" => r.program,
          "referrer_usr" => r.referrer
        }

        redirect(conn, r, "$referral_click", props)

      :error ->
        KetWeb.Problem.send(conn, Ket.Error.new(:not_found, "no such referral code"))
    end
  end

  @doc "`GET /l/<slug>`."
  def link(conn, slug) do
    case Links.resolve(slug) do
      {:ok, l} ->
        utm = Map.new(l.utm, fn {k, v} -> {"utm_" <> k, v} end)
        redirect(conn, l, "$link_click", Map.merge(utm, %{"link" => l.link, "slug" => l.slug}))

      :error ->
        KetWeb.Problem.send(conn, Ket.Error.new(:not_found, "no such link"))
    end
  end

  defp redirect(conn, hit, event, props) do
    sent =
      conn
      |> put_resp_header("location", hit.location)
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("referrer-policy", "no-referrer-when-downgrade")
      |> send_resp(302, "")

    click(conn, hit.env_id, event, props)
    sent
  end

  # after the response: a lost click never fails the redirect
  defp click(conn, env_id, event, props) do
    ip = ClientIP.ip(conn)
    ua = header(conn, "user-agent") || ""

    with {:ok, anon} <- Cookieless.anonymous_id(env_id, ip, ua, conn.host || "") do
      props = if r = header(conn, "referer"), do: Map.put(props, "$referrer", r), else: props

      Ket.Growth.emit(env_id, %{"event" => event, "anonymous_id" => anon, "properties" => props},
        ip: ip
      )
    end

    :ok
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
