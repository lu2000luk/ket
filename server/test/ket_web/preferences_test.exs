defmodule KetWeb.PreferencesTest do
  # The hosted preference center and unsubscribe pages (roadmap #118, 05 §11.8, §12.3, RFC 8058): no-JS HTML, the
  # signed user token as the only credential, region defaults on the page, saves committed before the answer, the
  # one-click POST, and the topic carried by an unsubscribe token. The app env is node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Test
  import Plug.Conn, only: [put_req_header: 3]

  alias Ket.Messaging.{Links, Subscriptions}
  alias Ket.Ops
  alias Ket.Test.ConnectorsFixture
  alias KetWeb.Preferences

  setup do
    c = ConnectorsFixture.tenancy()

    for {key, name, chs} <- [
          {"news", "News & offers", ["email"]},
          {"tips", "Tips", ["email", "in_app"]}
        ] do
      {:ok, _} =
        Ops.run("topics.create", c.admin, %{
          project_id: c.project,
          key: key,
          name: name,
          channels: chs
        })
    end

    {:ok, _} =
      Ops.run("messaging_settings.update", c.admin, %{
        env_id: c.env,
        preference_center: %{accent_color: "#ffcc00"}
      })

    user = Ket.ID.derive_user(c.env, :app_user, "u1")
    Map.merge(c, %{user: user, token: Links.user_token(c.env, user)})
  end

  defp get(kind, token), do: Preferences.call(conn(:get, "/p/v1/#{kind}/#{token}"), kind, token)

  defp post(kind, token, body) do
    conn(:post, "/p/v1/#{kind}/#{token}", body)
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Preferences.call(kind, token)
  end

  defp statuses(c) do
    for s <- Subscriptions.for_user(c.project, c.env, c.user, true),
        into: %{},
        do: {{s.topic, s.channel}, {s.status, s.source}}
  end

  test "the page lists topics per channel with region defaults; a bad token is a 404", c do
    conn = get("prefs", c.token)
    assert conn.status == 200
    assert ["text/html; charset=utf-8"] = Plug.Conn.get_resp_header(conn, "content-type")
    assert ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")
    [csp] = Plug.Conn.get_resp_header(conn, "content-security-policy")
    assert csp =~ "default-src 'none'" and not (csp =~ "script-src")

    # names escaped, one checkbox per topic and channel, none checked: an unknown region needs an opt-in
    assert conn.resp_body =~ "News &amp; offers"
    assert conn.resp_body =~ ~s(name="s[tips][in_app]")
    assert length(Regex.scan(~r/type="checkbox"/, conn.resp_body)) == 3
    refute conn.resp_body =~ " checked"
    assert conn.resp_body =~ "--accent:#ffcc00;--on-accent:#000"
    assert conn.resp_body =~ "<header class=\"project\">App</header>"

    assert get("prefs", c.token <> "x").status == 404
    expired = Links.user_token(c.env, c.user, DateTime.add(DateTime.utc_now(), -91, :day))
    assert get("prefs", expired).status == 404
  end

  test "saving records every shown choice before answering; unsubscribe from all; an opt-in clears it",
       c do
    conn = post("prefs", c.token, "action=save&s[news][email]=1&s[tips][in_app]=1")
    assert conn.status == 200 and conn.resp_body =~ "Your preferences are saved."

    assert statuses(c) == %{
             {"news", "email"} => {"opted_in", "preference_center"},
             {"tips", "email"} => {"opted_out", "preference_center"},
             {"tips", "in_app"} => {"opted_in", "preference_center"}
           }

    assert get("prefs", c.token).resp_body =~ ~s(name="s[news][email]" value="1" checked)

    conn = post("prefs", c.token, "action=all")
    assert conn.resp_body =~ "unsubscribed from all"
    assert Subscriptions.unsubscribed_all?(c.env, c.user)
    assert statuses(c) |> Map.values() |> Enum.all?(&(elem(&1, 0) == "opted_out"))

    assert get("prefs", c.token).resp_body =~ "Turn a topic on to receive it again"

    post("prefs", c.token, "action=save&s[tips][email]=1")
    refute Subscriptions.unsubscribed_all?(c.env, c.user)
    assert statuses(c)[{"tips", "email"}] == {"opted_in", "preference_center"}
  end

  test "unsubscribe: GET only asks; the RFC 8058 POST leaves the token's topic at once", c do
    token = Links.user_token(c.env, c.user, DateTime.utc_now(), "news")

    conn = get("u", token)
    assert conn.status == 200 and conn.resp_body =~ "News &amp; offers"
    assert conn.resp_body =~ ~s(<form method="post")

    assert Subscriptions.for_user(c.project, c.env, c.user, false)
           |> Enum.all?(&(&1.source == nil))

    conn = post("u", token, "List-Unsubscribe=One-Click")
    assert conn.status == 200 and conn.resp_body == ""
    assert statuses(c)[{"news", "email"}] == {"opted_out", "one_click"}
    assert statuses(c)[{"tips", "email"}] == {"opted_out", nil}
    refute Subscriptions.unsubscribed_all?(c.env, c.user)
  end

  test "unsubscribe without a topic leaves all marketing; the page links to the preferences", c do
    conn = post("u", c.token, "")
    assert conn.status == 200 and conn.resp_body =~ "You’re unsubscribed"
    assert conn.resp_body =~ "/p/v1/prefs/"
    assert Subscriptions.unsubscribed_all?(c.env, c.user)
    assert {"opted_out", "one_click"} = statuses(c)[{"tips", "in_app"}]
  end

  test "the public listener routes /p/v1 to the pages", c do
    conn = KetWeb.PathDispatch.call(conn(:get, "/p/v1/prefs/" <> c.token), [:edge, :api, :ai])
    assert conn.status == 200 and conn.resp_body =~ "Subscription preferences"
    assert KetWeb.PathDispatch.call(conn(:put, "/p/v1/u/" <> c.token), [:edge]).status == 405
  end

  test "the template's unsubscribe URL carries the send's topic", c do
    url = Links.user_url(:unsubscribe, c.env, c.user, DateTime.utc_now(), "news")
    [_, token] = String.split(url, "/p/v1/u/")
    assert {:ok, %{topic: "news", user_id: u}} = Links.verify_user_token(token)
    assert u == c.user
    assert {:ok, %{topic: nil}} = Links.verify_user_token(c.token)
  end
end
