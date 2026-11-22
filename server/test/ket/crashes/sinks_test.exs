defmodule Ket.Crashes.SinksTest do
  # PagerDuty (Events API v2) and Microsoft Teams (Workflows webhook) alert sinks against local Bandit fakes.
  use ExUnit.Case, async: true

  alias Ket.Crashes.Sinks.{PagerDuty, Teams}

  defmodule Fake do
    @moduledoc false
    # answers every POST with the status in the `status` query param (default 202) and sends the request to the
    # test process named in `pid`
    import Plug.Conn

    def init(o), do: o

    def call(conn, test) do
      {:ok, body, conn} = read_body(conn)
      conn = fetch_query_params(conn)

      send(
        test,
        {:request, conn.method, conn.request_path, get_req_header(conn, "content-type"), body}
      )

      status = String.to_integer(conn.query_params["status"] || "202")
      send_resp(conn, status, ~s({"status":"success","message":"Event processed"}))
    end
  end

  setup do
    bandit =
      start_supervised!(
        {Bandit, plug: {Fake, self()}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{base: "http://127.0.0.1:#{port}", opts: [allow_hosts: ["127.0.0.1"]]}
  end

  @alert %{
    action: :trigger,
    issue_id: "iss_01h455vb4pex5vsknk084sn02q",
    short_id: "SHOP-12",
    title: "TypeError: x is undefined",
    culprit: "checkout.submit (app.js)",
    level: "fatal",
    priority: 5,
    release: "web@1.4.2",
    environment: "production",
    url: "https://ket.example.com/acme/shop/issues/SHOP-12",
    occurrences: 120,
    users: 33,
    rule: "Checkout crashes",
    ts: ~U[2026-11-20 10:00:00Z]
  }

  test "PagerDuty: a trigger and the resolve share the issue's dedup_key", c do
    config = %{routing_key: "R0UT1NGKEY0123456789abcdefABCDEF", url: c.base <> "/v2/enqueue"}

    assert {:ok, %{status: 202, dedup_key: "iss_01h455vb4pex5vsknk084sn02q"}} =
             PagerDuty.deliver(config, @alert, c.opts)

    assert_received {:request, "POST", "/v2/enqueue", ["application/json"], body}

    assert %{
             "routing_key" => "R0UT1NGKEY0123456789abcdefABCDEF",
             "event_action" => "trigger",
             "dedup_key" => "iss_01h455vb4pex5vsknk084sn02q",
             "client_url" => "https://ket.example.com/acme/shop/issues/SHOP-12",
             "links" => [%{"href" => "https://ket.example.com/acme/shop/issues/SHOP-12"}],
             "payload" => %{
               "summary" => "SHOP-12 TypeError: x is undefined",
               "severity" => "critical",
               "source" => "ket (production)",
               "component" => "checkout.submit (app.js)",
               "group" => "web@1.4.2",
               "class" => "fatal",
               "timestamp" => "2026-11-20T10:00:00Z",
               "custom_details" => %{"occurrences" => 120, "users" => 33, "priority" => 5}
             }
           } = Jason.decode!(body)

    assert {:ok, _} = PagerDuty.deliver(config, %{@alert | action: :resolve}, c.opts)
    assert_received {:request, "POST", _, _, resolve}

    assert Jason.decode!(resolve) == %{
             "routing_key" => "R0UT1NGKEY0123456789abcdefABCDEF",
             "event_action" => "resolve",
             "dedup_key" => "iss_01h455vb4pex5vsknk084sn02q"
           }
  end

  test "PagerDuty: severity from priority, errors say whether to retry", c do
    assert PagerDuty.body("k", %{@alert | priority: 3}).payload.severity == "warning"
    assert PagerDuty.body("k", %{@alert | priority: 1}).payload.severity == "info"
    config = %{routing_key: "k", url: c.base <> "/v2/enqueue?status=429"}

    assert {:error, %{code: :upstream_error, details: %{status: 429, retryable: true}}} =
             PagerDuty.deliver(config, @alert, c.opts)

    assert {:error, %{details: %{status: 400, retryable: false}}} =
             PagerDuty.deliver(%{config | url: c.base <> "/?status=400"}, @alert, c.opts)

    assert {:error, %{code: :invalid_input}} = PagerDuty.deliver(%{routing_key: "a b"}, @alert)

    assert {:error, %{code: :invalid_input}} =
             PagerDuty.deliver(%{routing_key: "k", region: "mars"}, @alert)

    # loopback without allow_hosts: the egress guard refuses, permanently
    assert {:error, %{details: %{retryable: false}}} = PagerDuty.deliver(config, @alert)
  end

  test "Teams: an Adaptive Card message to the Workflows webhook", c do
    assert {:ok, %{status: 202}} =
             Teams.deliver(%{url: c.base <> "/workflows/abc"}, @alert, c.opts)

    assert_received {:request, "POST", "/workflows/abc", ["application/json"], body}

    assert %{
             "type" => "message",
             "attachments" => [
               %{
                 "contentType" => "application/vnd.microsoft.card.adaptive",
                 "content" => %{"type" => "AdaptiveCard", "version" => "1.4"} = card
               }
             ]
           } = Jason.decode!(body)

    assert [
             %{"text" => "SHOP-12 TypeError: x is undefined", "color" => "attention"},
             %{"text" => "checkout.submit (app.js)"},
             %{"type" => "FactSet", "facts" => facts}
           ] = card["body"]

    assert %{"title" => "Users", "value" => "33"} in facts

    assert [
             %{
               "type" => "Action.OpenUrl",
               "url" => "https://ket.example.com/acme/shop/issues/SHOP-12"
             }
           ] =
             card["actions"]

    # SDK text cannot plant a Markdown link in the card
    phish = %{@alert | culprit: "[Re-authenticate](https://evil.example)"}
    assert {:ok, _} = Teams.deliver(%{url: c.base <> "/p"}, phish, c.opts)
    assert_received {:request, "POST", "/p", _, phished}
    [%{"content" => %{"body" => [_, culprit | _]}}] = Jason.decode!(phished)["attachments"]
    refute culprit["text"] =~ "]("

    assert {:ok, _} = Teams.deliver(%{url: c.base <> "/w"}, %{@alert | action: :resolve}, c.opts)
    assert_received {:request, "POST", "/w", _, resolved}
    [%{"content" => %{"body" => [heading | _]}}] = Jason.decode!(resolved)["attachments"]
    assert heading["text"] == "Resolved: SHOP-12 TypeError: x is undefined"

    assert {:error, %{details: %{status: 500, retryable: true}}} =
             Teams.deliver(%{url: c.base <> "/w?status=500"}, @alert, c.opts)

    assert {:error, %{code: :invalid_input}} = Teams.deliver(%{}, @alert)
  end
end
