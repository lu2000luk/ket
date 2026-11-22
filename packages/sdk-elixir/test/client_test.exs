defmodule KetSdk.ClientTest do
  # SDK_SPEC.md §4 behaviour with a fake transport and a fake clock: the test answers every request itself.
  use ExUnit.Case, async: true

  alias KetSdk.{FakeAdapter, Wire}

  @t0 1_795_168_800_000

  setup do
    name = :"ket_client_#{System.unique_integer([:positive])}"
    # supervised, so it outlives the client's shutdown drain
    clock = start_supervised!({Agent, fn -> @t0 end}, id: :clock)
    %{name: name, clock: clock}
  end

  defp start(ctx, opts \\ []) do
    clock = ctx.clock

    opts =
      Keyword.merge(
        [
          name: ctx.name,
          key: "ket_sk_test",
          host: "http://ket.test/",
          adapter: {FakeAdapter, self()},
          clock: fn -> Agent.get(clock, & &1) end,
          flush_at: 100,
          flush_interval: 60_000,
          crashes: false,
          shutdown_timeout: 1000
        ],
        opts
      )

    start_supervised!({KetSdk, opts})
    ctx.name
  end

  defp flush_async(name), do: Task.async(fn -> KetSdk.flush(name) end)

  defp next_req do
    assert_receive {:ket_req, from, req}, 2000
    {from, req}
  end

  defp header(
         <<"KPK", 1, codec, flags, count::little-16, id::binary-16, sent::little-64,
           len::little-32, _::binary>>
       ),
       do: %{codec: codec, flags: flags, count: count, id: id, sent: sent, len: len}

  defp body(frame), do: binary_part(frame, 36, byte_size(frame) - 36)
  defp advance(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))
  defp has?(bin, s), do: :binary.match(bin, s) != :nomatch

  test "capture builds the canonical frame and posts it with the sk key", ctx do
    name = start(ctx)

    assert :ok =
             KetSdk.capture(name, %{event: "signup", user_id: "u1", properties: [plan: "pro"]})

    task = flush_async(name)
    {from, req} = next_req()

    assert req.method == :post
    assert req.url == "http://ket.test/i/v1/batch"
    assert {"authorization", "Bearer ket_sk_test"} in req.headers
    assert {"content-type", "application/vnd.ket.kpk"} in req.headers
    h = header(req.body)
    assert %{codec: 0, flags: 0, count: 1, sent: @t0} = h

    lib = [{"$lib", "ket-elixir"}, {"$lib_version", "0.1.0"}]

    ev = %{
      event: "signup",
      ts: @t0,
      app_user_id: "u1",
      context: lib,
      properties: [{"plan", "pro"}]
    }

    assert body(req.body) == elem(Wire.encode_body(%{events: [ev]}), 0)

    FakeAdapter.reply(from, {:ok, 200, [], "{}"})
    assert Task.await(task) == :ok
    assert %{queued: 0, framed: 0, dropped: 0} = KetSdk.stats(name)
  end

  test "set_consent records a decision; consent per event sets the bitmask", ctx do
    name = start(ctx)

    KetSdk.set_consent(name,
      user_id: "u1",
      purposes: %{analytics: true, marketing: false},
      policy_version: "3"
    )

    KetSdk.capture(name, %{
      event: "a",
      user_id: "u1",
      consent: %{analytics: true, personalization: true}
    })

    KetSdk.capture(name, %{event: "b", user_id: "u1"})
    task = flush_async(name)
    {from, req} = next_req()
    lib = [{"$lib", "ket-elixir"}, {"$lib_version", "0.1.0"}]

    states = %{
      "analytics" => "granted",
      "marketing" => "denied",
      "personalization" => "denied",
      "replay" => "denied",
      "ai_logging" => "denied"
    }

    evs = [
      %{
        event: "$consent",
        ts: @t0,
        app_user_id: "u1",
        context: lib,
        consent: 0x4001,
        properties: %{"purposes" => states, "source" => "api", "policy_version" => "3"}
      },
      %{event: "a", ts: @t0, app_user_id: "u1", context: lib, consent: 0x4005, properties: %{}},
      %{event: "b", ts: @t0, app_user_id: "u1", context: lib, properties: %{}}
    ]

    # the client normalizes properties the same way before encoding
    evs = Enum.map(evs, fn e -> e |> KetSdk.Limits.sanitize() |> elem(1) end)
    assert body(req.body) == elem(Wire.encode_body(%{events: evs}), 0)
    assert KetSdk.consent_bits(%{"analytics" => true, "ai_logging" => true}) == 0x4011
    FakeAdapter.reply(from, {:ok, 200, [], "{}"})
    Task.await(task)
  end

  test "identify, alias and group map to their $ events", ctx do
    name = start(ctx)
    KetSdk.identify(name, user_id: "u1", anonymous_id: "a1", set: %{plan: "pro"})
    KetSdk.alias(name, user_id: "u2", previous_id: "u1")

    KetSdk.group(name,
      user_id: "u1",
      group_type: "company",
      group_key: "acme",
      properties: %{seats: 3}
    )

    task = flush_async(name)
    {from, req} = next_req()
    assert header(req.body).count == 3

    for s <- [
          "$identify",
          "$create_alias",
          "$previous_id",
          "$groupidentify",
          "$group_type",
          "acme"
        ],
        do: assert(has?(req.body, s), s)

    FakeAdapter.reply(from, {:ok, 200, [], ""})
    Task.await(task)
  end

  test "flush_at sends without a flush call", ctx do
    name = start(ctx, flush_at: 2)
    KetSdk.capture(name, event: "a", user_id: "u")
    KetSdk.capture(name, event: "b", user_id: "u")
    {from, req} = next_req()
    assert header(req.body).count == 2
    FakeAdapter.reply(from, {:ok, 200, [], ""})
  end

  test "503 with Retry-After: backoff, then the same frame resent with RETRY", ctx do
    name = start(ctx)
    KetSdk.capture(name, event: "a", user_id: "u")
    task = flush_async(name)
    {from, r1} = next_req()
    FakeAdapter.reply(from, {:ok, 503, [{"retry-after", "5"}], ""})
    assert Task.await(task) == :ok
    assert %{retries: 1, framed: 1} = KetSdk.stats(name)

    # still inside the Retry-After window: nothing is sent
    advance(ctx, 1000)
    send(GenServer.whereis(name), :tick)
    assert KetSdk.stats(name).framed == 1
    refute_received {:ket_req, _, _}

    advance(ctx, 5000)
    send(GenServer.whereis(name), :tick)
    {from, r2} = next_req()
    h1 = header(r1.body)
    h2 = header(r2.body)
    assert h2.id == h1.id
    assert h2.flags == 4
    assert h2.sent == @t0 + 6000
    assert body(r2.body) == body(r1.body)
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    assert KetSdk.flush(name) == :ok
    # the retry delta went out in no frame yet: it rides on the next one
    assert %{framed: 0, retries: 1} = KetSdk.stats(name)
  end

  test "413 splits into two new batches carrying the derived uuids", ctx do
    name = start(ctx)
    for i <- 1..3, do: KetSdk.capture(name, event: "e#{i}", user_id: "u")
    task = flush_async(name)
    {from, r1} = next_req()
    id = Wire.uuid_string(header(r1.body).id)
    FakeAdapter.reply(from, {:ok, 413, [], ""})

    {from, r2} = next_req()
    assert %{count: 2} = header(r2.body)
    assert Wire.uuid_string(header(r2.body).id) != id
    assert has?(r2.body, Wire.uuid_bytes(Wire.derive_uuid(@t0, id, 0)))
    assert has?(r2.body, Wire.uuid_bytes(Wire.derive_uuid(@t0, id, 1)))
    FakeAdapter.reply(from, {:ok, 200, [], ""})

    {from, r3} = next_req()
    assert %{count: 1} = header(r3.body)
    assert has?(r3.body, Wire.uuid_bytes(Wire.derive_uuid(@t0, id, 2)))
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    assert Task.await(task) == :ok
  end

  test "415 re-encodes a zstd frame uncompressed with the same batch id", ctx do
    name = start(ctx)

    KetSdk.capture(name,
      event: "big",
      user_id: "u",
      properties: %{s: String.duplicate("abcd", 2000)}
    )

    task = flush_async(name)
    {from, r1} = next_req()
    h1 = header(r1.body)
    assert h1.codec == if(Wire.zstd?(), do: 3, else: 1)
    FakeAdapter.reply(from, {:ok, 415, [], ""})

    {from, r2} = next_req()
    h2 = header(r2.body)
    assert h2.codec == 0 and h2.id == h1.id and h2.flags == 4
    assert has?(r2.body, Wire.uuid_bytes(Wire.derive_uuid(@t0, Wire.uuid_string(h1.id), 0)))
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    assert Task.await(task) == :ok
  end

  test "400 unsupported_wire_version resends the batch as JSON", ctx do
    name = start(ctx)
    KetSdk.capture(name, event: "a", user_id: "u", properties: %{n: 1})
    task = flush_async(name)
    {from, r1} = next_req()
    FakeAdapter.reply(from, {:ok, 400, [], ~s({"code":"unsupported_wire_version"})})

    {from, r2} = next_req()
    assert {"content-type", "application/json"} in r2.headers
    j = KetSdk.TestJSON.plain(r2.body)
    id = Wire.uuid_string(header(r1.body).id)
    assert j["batch_id"] == id
    assert [%{"event" => "a", "uuid" => uuid, "properties" => %{"n" => 1}}] = j["events"]
    assert uuid == Wire.derive_uuid(@t0, id, 0)
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    assert Task.await(task) == :ok
  end

  test "401 pauses sending for an hour", ctx do
    name = start(ctx)
    KetSdk.capture(name, event: "a", user_id: "u")
    task = flush_async(name)
    {from, _} = next_req()
    FakeAdapter.reply(from, {:ok, 401, [], ""})
    assert Task.await(task) == :ok
    KetSdk.capture(name, event: "b", user_id: "u")
    assert KetSdk.flush(name) == :ok
    refute_received {:ket_req, _, _}
    assert %{paused: true, framed: 1, queued: 1} = KetSdk.stats(name)
  end

  test "other 4xx drops the batch and counts it", ctx do
    name = start(ctx)
    KetSdk.capture(name, event: "a", user_id: "u")
    task = flush_async(name)
    {from, _} = next_req()
    FakeAdapter.reply(from, {:ok, 400, [], "{}"})
    assert Task.await(task) == :ok
    assert %{dropped: 1, framed: 0} = KetSdk.stats(name)
  end

  test "a full queue drops the oldest, and SDK_STATS reports it", ctx do
    name = start(ctx, max_queue: 2)
    for i <- 0..2, do: KetSdk.capture(name, event: "e#{i}", user_id: "u")
    task = flush_async(name)
    {from, req} = next_req()
    assert header(req.body).count == 2
    refute has?(req.body, "e0")
    assert has?(req.body, "e1") and has?(req.body, "e2")
    assert has?(req.body, "queue_len") and has?(req.body, "dropped")
    # the delta is in the frame now
    assert KetSdk.stats(name).dropped == 0
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    assert Task.await(task) == :ok
  end

  test "bad input never raises; bad events are dropped and counted", ctx do
    name = start(ctx)
    assert :ok = KetSdk.capture(name, :not_a_map)
    assert :ok = KetSdk.capture(name, event: "no_ids")
    assert :ok = KetSdk.capture(name, event: "bad_uuid", user_id: "u", uuid: "nope")
    assert :ok = KetSdk.capture(name, event: String.duplicate("x", 201), user_id: "u")

    assert :ok =
             KetSdk.capture(:"not_started_#{System.unique_integer()}", event: "a", user_id: "u")

    assert %{errors: 1, dropped: 3, queued: 0} = KetSdk.stats(name)
  end

  test "unrepresentable values are dropped and counted", ctx do
    name = start(ctx)
    KetSdk.capture(name, event: "a", user_id: "u", properties: %{pid: self(), ok: 1})
    assert %{dropped_values: 1, queued: 1} = KetSdk.stats(name)
  end

  test "before_send can redact or drop", ctx do
    before = fn
      %{event: "secret"} -> nil
      e -> %{e | properties: [{"redacted", true}]}
    end

    name = start(ctx, before_send: before)
    KetSdk.capture(name, event: "secret", user_id: "u")
    KetSdk.capture(name, event: "a", user_id: "u", properties: %{email: "x@y.z"})
    task = flush_async(name)
    {from, req} = next_req()
    assert header(req.body).count == 1
    refute has?(req.body, "x@y.z")
    assert has?(req.body, "redacted")
    FakeAdapter.reply(from, {:ok, 200, [], ""})
    Task.await(task)
  end

  test "shutdown drains the queue", ctx do
    name = start(ctx, adapter: {FakeAdapter, {:auto, self()}})
    KetSdk.capture(name, event: "late", user_id: "u")
    stop_supervised!(KetSdk.child_spec(name: name).id)
    assert_received {:ket_req, _, req}
    assert has?(req.body, "late")
  end
end
