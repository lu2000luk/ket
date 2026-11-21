defmodule KetSdk.CrashTest do
  # Crash envelopes (06 §2.2): manual reports, the :logger handler, the rate bound and the Plug context.
  # Not async: the :logger handler sees every process's crash reports.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias KetSdk.{FakeAdapter, TestJSON}

  setup ctx do
    name = :"ket_crash_#{System.unique_integer([:positive])}"

    start_supervised!(
      {KetSdk,
       name: name,
       key: "ket_sk_test",
       host: "http://ket.test",
       adapter: {FakeAdapter, self()},
       release: "api@1.2.3",
       environment: "production",
       crash_rate: ctx[:crash_rate] || 2,
       flush_at: 1000,
       flush_interval: 600_000,
       shutdown_timeout: 100}
    )

    %{name: name}
  end

  # [{item header, payload}] of an envelope
  defp parse(body) do
    [header, rest] = String.split(body, "\n", parts: 2)
    {TestJSON.plain(header), items(rest)}
  end

  defp items(""), do: []

  defp items(bin) do
    [ih, rest] = String.split(bin, "\n", parts: 2)
    h = TestJSON.plain(ih)
    len = h["length"]
    <<payload::binary-size(^len), "\n", rest::binary>> = rest
    [{h, TestJSON.plain(payload)} | items(rest)]
  end

  defp next_crash do
    assert_receive {:ket_req, from, req}, 2000
    assert req.url == "http://ket.test/i/v1/envelope"
    assert {"content-type", "application/x-ket-envelope"} in req.headers
    {from, parse(req.body)}
  end

  test "capture_exception sends a ket.crash envelope with user, flags, release", %{name: name} do
    KetSdk.set_user("u_42", "a_1")
    Logger.metadata(request_id: "req-9")
    KetSdk.Crash.note_flag("new-checkout", "on")

    try do
      raise ArgumentError, "bad cart"
    rescue
      e ->
        KetSdk.capture_exception(e,
          name: name,
          stacktrace: __STACKTRACE__,
          tags: %{route: "/cart"}
        )
    end

    {from, {header, [{ih, c}]}} = next_crash()
    assert header["sdk"]["name"] == "ket.elixir"
    assert header["event_id"] == c["event_id"]
    assert ih["type"] == "ket.crash"

    assert %{
             "platform" => "elixir",
             "level" => "error",
             "handled" => true,
             "release" => "api@1.2.3",
             "environment" => "production",
             "user" => %{"app_user_id" => "u_42", "anonymous_id" => "a_1"},
             "tags" => %{"route" => "/cart", "request_id" => "req-9"},
             "extra" => %{"$active_flags" => %{"new-checkout" => "on"}}
           } = c

    assert [
             %{
               "type" => "ArgumentError",
               "value" => "bad cart",
               "stacktrace" => %{"frames" => frames}
             }
           ] =
             c["exception"]

    assert %{"function" => "test capture_exception" <> _, "module" => "KetSdk.CrashTest"} =
             List.last(frames)

    FakeAdapter.reply(from, {:ok, 200, [], ~s({"accepted":1})})
  end

  test "the logger handler reports a crashed process once, unhandled", %{name: name} do
    _ = name

    {:ok, _} =
      Task.start(fn ->
        KetSdk.set_user("u_9")
        raise "kaboom"
      end)

    {from, {_, [{_, c}]}} = next_crash()
    assert c["handled"] == false
    assert [%{"type" => "RuntimeError", "value" => "kaboom"}] = c["exception"]
    assert c["user"]["app_user_id"] == "u_9"
    FakeAdapter.reply(from, {:ok, 200, [], "{}"})

    # the same crash's second log line (proc_lib after Task) is not a second crash: a flush sends nothing more
    assert flush(name) == :ok
    refute_received {:ket_req, _, _}
    assert stats(name).queued == 0
  end

  test "past crash_rate a minute, crashes are dropped and told in a client_report", %{name: name} do
    for i <- 1..3, do: KetSdk.capture_message("m#{i}", name: name)
    {from, {_, [{_, c1}]}} = next_crash()
    assert c1["message"] == "m1"
    FakeAdapter.reply(from, {:ok, 200, [], "{}"})

    {from, {_, [{_, c2}, {rh, report}]}} = next_crash()
    assert c2["message"] == "m2"
    assert rh["type"] == "client_report"

    assert report["discarded_events"] == [
             %{"reason" => "ratelimit_backoff", "category" => "error", "quantity" => 1}
           ]

    FakeAdapter.reply(from, {:ok, 200, [], "{}"})
    assert flush(name) == :ok
    assert stats(name) == %{queued: 0, dropped: %{}, inflight: false}
  end

  @tag crash_rate: 100
  test "a full queue drops the oldest waiting crash, never the one in flight", %{name: name} do
    for i <- 1..31, do: KetSdk.capture_message("m#{i}", name: name)
    {from, {_, [{_, c1}]}} = next_crash()
    assert c1["message"] == "m1"
    # m1 is in flight; m31 overflowed the queue of 30, so m2 (waiting) is the one dropped
    queue = :sys.get_state(Module.concat(name, "Crash")).queue
    assert length(queue) == 30
    assert [m1, m3 | _] = Enum.map(queue, fn {_, p} -> TestJSON.plain(p)["message"] end)
    assert {m1, m3} == {"m1", "m3"}
    FakeAdapter.reply(from, {:ok, 200, [], "{}"})

    {from, {_, [{_, c3}, {_, report}]}} = next_crash()
    assert c3["message"] == "m3"

    assert report["discarded_events"] == [
             %{"reason" => "queue_overflow", "category" => "error", "quantity" => 1}
           ]

    FakeAdapter.reply(from, {:ok, 200, [], "{}"})
  end

  test "KetSdk.Plug records the request without credentials or query", %{name: name} do
    conn =
      Plug.Test.conn(:post, "http://shop.test/cart?token=secret")
      |> Plug.Conn.put_req_header("authorization", "Bearer x")
      |> Plug.Conn.put_req_header("user-agent", "t")

    KetSdk.Plug.call(conn, KetSdk.Plug.init(name: name))
    KetSdk.Plug.report(conn, %{kind: :error, reason: %RuntimeError{message: "x"}, stack: []})
    {from, {_, [{_, c}]}} = next_crash()
    assert c["request"]["method"] == "POST"
    assert c["request"]["url"] == "http://shop.test/cart"
    assert c["request"]["headers"]["user-agent"] == "t"
    refute Map.has_key?(c["request"]["headers"], "authorization")
    assert c["handled"] == false
    FakeAdapter.reply(from, {:ok, 200, [], "{}"})
  end

  defp stats(name), do: GenServer.call(Module.concat(name, "Crash"), :stats)
  defp flush(name), do: GenServer.call(Module.concat(name, "Crash"), :flush, 20_000)
end
