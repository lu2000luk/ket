defmodule Ket.AlertRules.ChannelsTest do
  # The #232 channels of Ket.Alerts.Channels (12 §4.3) against a local fake (Bandit on port 0): ntfy, Gotify,
  # Matrix, Mattermost, Telegram, Grafana IRM and Alertmanager bodies, auth headers, native and opt-in resolves,
  # the dry checks, and a 429 with Retry-After on every one of them. The Ket.Alerts env is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Alerts.Channels

  defmodule Fake do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)

      send(
        :persistent_term.get({__MODULE__, :pid}),
        {:http, conn.method, conn.request_path, Map.new(conn.req_headers), body}
      )

      cond do
        String.starts_with?(conn.request_path, "/limited") ->
          conn |> put_resp_header("retry-after", "7") |> send_resp(429, "slow down")

        String.starts_with?(conn.request_path, "/discord-limited") ->
          conn |> put_resp_header("x-ratelimit-reset-after", "2.4") |> send_resp(429, "")

        String.ends_with?(conn.request_path, "/getMe") ->
          send_resp(conn, 200, ~s({"ok":true,"result":{"id":1}}))

        String.starts_with?(conn.request_path, "/tg-bad") ->
          send_resp(conn, 200, ~s({"ok":false,"description":"Bad Request: chat not found"}))

        String.contains?(conn.request_path, "sendMessage") ->
          send_resp(conn, 200, ~s({"ok":true,"result":{}}))

        String.contains?(conn.request_path, "/_matrix/") ->
          send_resp(conn, 200, ~s({"event_id":"$e"}))

        true ->
          send_resp(conn, 200, "{}")
      end
    end
  end

  setup do
    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    :persistent_term.put({Fake, :pid}, self())
    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"], telegram_api: base)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Alerts)
      :persistent_term.erase({Fake, :pid})
    end)

    %{base: base}
  end

  @msg %{
    title: "Disk low",
    text: "min disk.free_ratio = 0.08 (< 0.15) over 5 min",
    severity: "critical",
    url: "https://ket.example.com/admin/alerts?incident=inc_1",
    dedup_key: "alr_1|node=a",
    delivery_id: "ald_1",
    labels: %{"node" => "a", "alertname" => "Disk low"}
  }

  defp body! do
    assert_received {:http, _m, _p, _h, b}
    Jason.decode!(b)
  end

  test "ntfy: JSON publish with priority, tags, click; bearer or basic auth; resolves only on request",
       c do
    a = %{"type" => "ntfy", "url" => c.base <> "/", "topic" => "ops", "token" => "tk_1"}
    assert :ok = Channels.deliver(a, @msg)
    assert_received {:http, "POST", "/", %{"authorization" => "Bearer tk_1"}, b}

    assert %{"topic" => "ops", "title" => "Disk low", "priority" => 5, "tags" => ["critical"]} =
             body = Jason.decode!(b)

    assert body["click"] == @msg.url

    basic = Map.merge(Map.delete(a, "token"), %{"username" => "u", "password" => "p"})
    assert :ok = Channels.deliver(basic, %{@msg | severity: "info"})
    assert_received {:http, "POST", "/", %{"authorization" => "Basic dTpw"}, b}
    assert %{"priority" => 2} = Jason.decode!(b)

    assert :ok = Channels.deliver(a, Map.put(@msg, :action, :resolve))
    refute_received {:http, _, _, _, _}

    assert :ok = Channels.deliver(a, Map.merge(@msg, %{action: :resolve, notify_resolved: true}))
    assert %{"priority" => 2, "tags" => ["white_check_mark"]} = body!()
  end

  test "gotify: /message with the app token, priority by severity, markdown and click extras; health",
       c do
    a = %{"type" => "gotify", "url" => c.base, "token" => "AppTok"}
    assert :ok = Channels.deliver(a, %{@msg | severity: "error"})
    assert_received {:http, "POST", "/message", %{"x-gotify-key" => "AppTok"}, b}

    assert %{
             "priority" => 8,
             "extras" => %{
               "client::display" => %{"contentType" => "text/markdown"},
               "client::notification" => %{"click" => %{"url" => _}}
             }
           } = Jason.decode!(b)

    assert :ok = Channels.check(a)
    assert_received {:http, "GET", "/health", _, _}
  end

  test "matrix: an m.notice PUT with the delivery id as txn id and an escaped HTML body", c do
    a = %{
      "type" => "matrix",
      "url" => c.base,
      "room_id" => "!room:hs.example",
      "token" => "syt_x"
    }

    assert :ok = Channels.deliver(a, %{@msg | title: "a <b> & c"})
    assert_received {:http, "PUT", path, %{"authorization" => "Bearer syt_x"}, b}
    assert path == "/_matrix/client/v3/rooms/%21room%3Ahs.example/send/m.room.message/ald_1"
    body = Jason.decode!(b)
    assert body["msgtype"] == "m.notice"
    assert body["formatted_body"] =~ "a &lt;b&gt; &amp; c"
    assert body["body"] =~ "[CRITICAL] a <b> & c"

    assert {:error, "matrix needs room_id and token"} =
             Channels.deliver(Map.delete(a, "room_id"), @msg)
  end

  test "mattermost: text with overrides, cut to 16383 chars", c do
    a = %{
      "type" => "mattermost",
      "url" => c.base <> "/hooks/x",
      "username" => "ket",
      "channel" => "ops"
    }

    assert :ok = Channels.deliver(a, %{@msg | text: String.duplicate("x", 20_000)})
    assert %{"text" => text, "username" => "ket", "channel" => "ops"} = body!()
    assert String.length(text) == 16_383
  end

  test "telegram: HTML sendMessage, silent for info, ok:false is an error; getMe health", c do
    a = %{"type" => "telegram", "token" => "123:abc", "chat_id" => "-100", "thread_id" => 7}
    assert :ok = Channels.deliver(a, @msg)
    assert_received {:http, "POST", "/bot123:abc/sendMessage", _, b}

    assert %{
             "chat_id" => "-100",
             "parse_mode" => "HTML",
             "message_thread_id" => 7,
             "disable_notification" => false,
             "text" => "<b>[CRITICAL] Disk low</b>" <> _
           } = Jason.decode!(b)

    assert :ok = Channels.deliver(a, %{@msg | severity: "info"})
    assert %{"disable_notification" => true} = body!()

    assert :ok = Channels.check(a)
    assert_received {:http, "GET", "/bot123:abc/getMe", _, _}

    Application.put_env(:ket, Ket.Alerts,
      allow_hosts: ["127.0.0.1"],
      telegram_api: c.base <> "/tg-bad"
    )

    assert {:error, "telegram: Bad Request: chat not found"} = Channels.deliver(a, @msg)
  end

  test "grafana IRM: alert_uid from the dedup key, alerting then ok (native resolve)", c do
    a = %{"type" => "grafana_irm", "url" => c.base <> "/irm", "token" => "glsa"}
    assert :ok = Channels.deliver(a, @msg)
    assert_received {:http, "POST", "/irm", %{"authorization" => "Bearer glsa"}, b}

    assert %{
             "alert_uid" => "alr_1|node=a",
             "state" => "alerting",
             "link_to_upstream_details" => _
           } =
             Jason.decode!(b)

    assert :ok = Channels.deliver(a, Map.put(@msg, :action, :resolve))
    assert %{"state" => "ok"} = body!()
  end

  test "alertmanager: one v2 alert with labels, endsAt ahead while firing and now on resolve",
       c do
    a = %{"type" => "alertmanager", "url" => c.base <> "/", "labels" => %{"team" => "ops"}}
    assert :ok = Channels.deliver(a, @msg)
    assert_received {:http, "POST", "/api/v2/alerts", _, b}
    assert [alert] = Jason.decode!(b)

    assert %{"alertname" => "Disk low", "severity" => "critical", "team" => "ops", "node" => "a"} =
             alert["labels"]

    {:ok, ends, _} = DateTime.from_iso8601(alert["endsAt"])
    assert DateTime.diff(ends, DateTime.utc_now()) > 100

    assert :ok = Channels.deliver(a, Map.put(@msg, :action, :resolve))
    assert [resolved] = body!()
    {:ok, ends, _} = DateTime.from_iso8601(resolved["endsAt"])
    assert DateTime.diff(ends, DateTime.utc_now()) <= 1
  end

  test "every new channel reports a 429's Retry-After; Discord's reset header too", c do
    limited = c.base <> "/limited"

    actions = [
      %{"type" => "ntfy", "url" => limited, "topic" => "t"},
      %{"type" => "gotify", "url" => limited, "token" => "t"},
      %{"type" => "matrix", "url" => limited, "room_id" => "!r:h", "token" => "t"},
      %{"type" => "mattermost", "url" => limited},
      %{"type" => "grafana_irm", "url" => limited},
      %{"type" => "alertmanager", "url" => limited}
    ]

    for a <- actions do
      assert {:error, "HTTP 429 (retry after 7 s)" = e} = Channels.deliver(a, @msg), a["type"]
      assert Channels.retry_after(e) == 7
    end

    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"], telegram_api: limited)

    assert {:error, "HTTP 429 (retry after 7 s)"} =
             Channels.deliver(%{"type" => "telegram", "token" => "1:a", "chat_id" => "1"}, @msg)

    assert {:error, "HTTP 429 (retry after 3 s)"} =
             Channels.deliver(%{"type" => "discord", "url" => c.base <> "/discord-limited"}, @msg)

    assert Channels.retry_after("HTTP 500") == nil
  end
end
