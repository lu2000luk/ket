defmodule KetSdk.FlagsClientTest do
  # Local evaluation (05 §6.3, §6.4) against a fake transport: rules, stream put/patch/resync, server-locality
  # flags, exposures, rules_path, bootstrap.
  use ExUnit.Case, async: true

  alias KetSdk.{FakeAdapter, Flags, JSON}

  @vectors Path.expand("../../flag-vectors/flags.json", __DIR__)
  @pro %{user: %{appId: "user-42", props: %{plan: "pro"}}}

  setup do
    v = @vectors |> File.read!() |> KetSdk.TestJSON.plain()
    %{name: :"ket_flags_#{System.unique_integer([:positive])}", payload: v["payloads"]["sdk"]}
  end

  defp start(ctx, opts \\ []) do
    opts =
      Keyword.merge(
        [
          name: ctx.name,
          key: "ket_sk_test",
          host: "http://ket.test",
          adapter: {FakeAdapter, self()},
          flags: true,
          crashes: false,
          flush_at: 1000,
          flush_interval: 600_000,
          remote_timeout: 5000,
          shutdown_timeout: 100
        ],
        opts
      )

    start_supervised!({KetSdk, opts})
    ctx.name
  end

  # the rules download and the stream it opens after
  defp load(ctx) do
    assert_receive {:ket_req, from, req}, 2000
    assert req.url == "http://ket.test/f/v1/rules"
    assert {"authorization", "Bearer ket_sk_test"} in req.headers
    assert Flags.evaluate(ctx.name, @pro, "bool-basic", false).error_code == "NOT_READY"
    FakeAdapter.reply(from, {:ok, 200, [{"etag", ~s("e7")}], JSON.encode!(ctx.payload)})
    assert_receive {:ket_stream_open, h, sreq, owner}, 2000
    assert sreq.url == "http://ket.test/f/v1/stream?since=7"
    assert Flags.ready(ctx.name) == :ok
    send(owner, {:ket_stream, h, {:status, 200, [{"content-type", "text/event-stream"}]}})
    {h, owner}
  end

  defp event(owner, h, ev, data) do
    send(owner, {:ket_stream, h, {:data, "event: #{ev}\ndata: #{JSON.encode!(data)}\n\n"}})
    :sys.get_state(owner)
  end

  defp flag(ctx, key), do: Enum.find(ctx.payload["flags"], &(&1["key"] == key))

  test "typed getters evaluate locally once the rules are in", ctx do
    name = start(ctx)
    load(ctx)
    assert Flags.enabled?(name, @pro, "bool-basic") == true
    assert Flags.get_string(name, @pro, "targets", "x") == "B"
    assert Flags.get_enum(name, @pro, "size", "small") == "large"
    assert Flags.get_int(name, @pro, "int", 0) == 9_007_199_254_740_991
    assert Flags.get_int(name, @pro, "bool-basic", 5) == 5

    assert Flags.evaluate(name, @pro, "bool-basic", 5, type: "integer").error_code ==
             "TYPE_MISMATCH"

    assert Flags.get_json(name, @pro, "missing", %{"a" => 1}) == %{"a" => 1}
  end

  test "a read logs one $flag_exposure per unit, flag and variant", ctx do
    name = start(ctx)
    load(ctx)
    assert Flags.enabled?(name, @pro, "bool-basic")
    assert Flags.enabled?(name, @pro, "bool-basic")
    assert Flags.peek(name, @pro, "targets", "x") == "B"
    assert KetSdk.stats(name).queued == 1
    # read flags are remembered for crash reports; peek is not a read
    assert Process.get(:"$ket_active_flags") == %{"bool-basic" => "on"}
  end

  test "stream: patch, a patch on another base refetches, put replaces", ctx do
    name = start(ctx)
    {h, owner} = load(ctx)

    off = Map.put(flag(ctx, "bool-basic"), "enabled", false)
    event(owner, h, "patch", %{version: 8, base: 7, upsert: [off], delete: ["kill"], sets: %{}})
    assert %{reason: "DISABLED", value: false} = Flags.evaluate(name, @pro, "bool-basic", nil)
    assert Flags.evaluate(name, @pro, "kill", nil).error_code == "FLAG_NOT_FOUND"

    send(
      owner,
      {:ket_stream, h, {:data, "event: patch\ndata: " <> JSON.encode!(%{version: 9, base: 3})}}
    )

    send(owner, {:ket_stream, h, {:data, "\n\n"}})
    assert_receive {:ket_stream_cancel, ^h}, 2000
    assert_receive {:ket_req, from, req}, 2000
    assert {"if-none-match", ~s("e7")} in req.headers
    FakeAdapter.reply(from, {:ok, 304, [], ""})
    assert_receive {:ket_stream_open, h2, sreq, ^owner}, 2000
    assert sreq.url =~ "since=8"

    send(owner, {:ket_stream, h2, {:status, 200, [{"content-type", "text/event-stream"}]}})
    event(owner, h2, "put", Map.put(ctx.payload, "version", 10))
    assert Flags.enabled?(name, @pro, "bool-basic") == true
  end

  test "an archived flag keeps its rules with reason STATIC until Ket drops it (OD-49)", ctx do
    name = start(ctx)
    {h, owner} = load(ctx)
    free = %{user: %{appId: "user-42", props: %{plan: "free"}}}

    assert %{value: true, variant: "on", reason: "STATIC", rule_id: "r1"} =
             Flags.evaluate(name, @pro, "archived", false)

    assert %{value: false, reason: "STATIC"} = Flags.evaluate(name, free, "archived", true)

    # 30 days after archiving the payload no longer has it: the caller's default
    event(owner, h, "patch", %{version: 8, base: 7, upsert: [], delete: ["archived"], sets: %{}})

    assert %{value: :mine, error_code: "FLAG_NOT_FOUND"} =
             Flags.evaluate(name, @pro, "archived", :mine)

    # flags.restore brings it back, no longer archived
    back = Map.delete(flag(ctx, "archived"), "archived")
    event(owner, h, "patch", %{version: 9, base: 8, upsert: [back], delete: [], sets: %{}})

    assert %{value: true, reason: "TARGETING_MATCH"} =
             Flags.evaluate(name, @pro, "archived", false)
  end

  test "a server that does not stream: polling", ctx do
    start(ctx)
    {h, owner} = load(ctx)
    send(owner, {:ket_stream, h, {:status, 503, []}})
    assert_receive {:ket_stream_cancel, ^h}, 2000
    assert :sys.get_state(owner).polling
  end

  test "polling that turns off and on again keeps one poll loop", ctx do
    start(ctx, poll_interval: 600_000)
    {h, owner} = load(ctx)
    send(owner, {:ket_stream, h, {:status, 503, []}})
    assert_receive {:ket_stream_cancel, ^h}, 2000
    %{polling: true, poll_t: t} = :sys.get_state(owner)
    assert is_reference(t)

    # the stream comes back (polling off), then fails again (polling on) before the first timer fired
    send(owner, :reopen)
    assert_receive {:ket_stream_open, h2, _, ^owner}, 2000
    send(owner, {:ket_stream, h2, {:status, 200, [{"content-type", "text/event-stream"}]}})
    refute event(owner, h2, "put", ctx.payload).polling
    send(owner, {:ket_stream, h2, {:status, 503, []}})
    assert_receive {:ket_stream_cancel, ^h2}, 2000
    assert %{polling: true, poll_t: ^t} = :sys.get_state(owner)
  end

  test "server-locality flags: one remote call per context, then the cache", ctx do
    name = start(ctx)
    load(ctx)
    task = Task.async(fn -> Flags.enabled?(name, @pro, "remote") end)
    assert_receive {:ket_req, from, req}, 2000
    assert req.url == "http://ket.test/f/v1/evaluate"
    body = KetSdk.TestJSON.plain(req.body)
    assert Enum.sort(body["keys"]) == ["remote", "remote-size"]
    assert body["context"]["user"]["appId"] == "user-42"

    resp = %{
      version: 7,
      flags: %{remote: %{value: true, variant: "on", reason: "TARGETING_MATCH", fv: 4}}
    }

    FakeAdapter.reply(from, {:ok, 200, [], JSON.encode!(resp)})
    assert Task.await(task) == true

    # cached: no request (the fake adapter would block until timeout and the default would come back)
    assert Flags.enabled?(name, @pro, "remote") == true
    refute_received {:ket_req, _, _}
  end

  test "rules_path: offline, no download, no stream", ctx do
    path = Path.join(System.tmp_dir!(), "#{ctx.name}.json")
    File.write!(path, JSON.encode!(ctx.payload))
    on_exit(fn -> File.rm(path) end)
    name = start(ctx, rules_path: path)
    assert Flags.ready(name) == :ok
    assert Flags.get_string(name, @pro, "targets", "x") == "B"
    refute_received {:ket_req, _, _}
    refute_received {:ket_stream_open, _, _, _}
  end

  test "bootstrap asks Ket for the client-visible flags", ctx do
    name = start(ctx)
    load(ctx)
    task = Task.async(fn -> Flags.bootstrap(name, %{user: %{appId: "u1", anonymousId: "a1"}}) end)
    assert_receive {:ket_req, from, req}, 2000
    assert KetSdk.TestJSON.plain(req.body)["client_only"] == true

    resp = %{
      version: 7,
      flags: %{x: %{value: true, variant: "on", reason: "SPLIT", fv: 2, id: "flg_x"}}
    }

    FakeAdapter.reply(from, {:ok, 200, [], JSON.encode!(resp)})
    assert {:ok, boot} = Task.await(task)

    assert %{"version" => 7, "anonymousId" => "a1", "appUserId" => "u1", "contextHash" => hash} =
             boot

    assert hash == Flags.fnv("a1|u1")

    assert boot["flags"]["x"] == %{
             "key" => "x",
             "value" => true,
             "variant" => "on",
             "reason" => "SPLIT",
             "flagVersion" => 2,
             "flagId" => "flg_x"
           }
  end

  test "fnv matches the JS identity hash" do
    # sdk-js util.ts hash("") is the offset basis in base 36
    assert Flags.fnv("") == Integer.to_string(0x811C9DC5, 36) |> String.downcase()
  end
end
