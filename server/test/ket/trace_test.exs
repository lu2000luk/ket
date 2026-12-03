defmodule Ket.TraceTest do
  # 13 §13: the process-local recorder (span tree, caps, aggregation, cross-process merge, late spans, head modes)
  use ExUnit.Case, async: true

  alias Ket.Trace

  defp start(meta \\ []),
    do:
      Trace.start(
        Keyword.merge([trace_id: :crypto.strong_rand_bytes(16), request_id: "req_t"], meta)
      )

  defp names(trace), do: Enum.map(trace.spans, & &1.name)
  defp by_name(trace, name), do: Enum.find(trace.spans, &(&1.name == name))

  test "without a trace every call is a no-op and span/3 still runs the function" do
    assert Trace.span("x", fn -> 41 + 1 end) == 42
    assert Trace.start_span("y") == nil
    assert :ok = Trace.event("e")
    assert :ok = Trace.set(a: 1)
    assert Trace.ctx() == nil
    assert Trace.child(nil, fn -> :ran end) == :ran
    assert Trace.finish() == nil
  end

  test "nested spans form a tree under the root; finish clears the process" do
    %{root_id: root} = start(name: "GET /x")

    assert Trace.span("outer", [k: "v"], fn ->
             Trace.span("inner", fn -> Trace.cached() end)
             Trace.event("point", n: 1)
             :done
           end) == :done

    h = Trace.start_span("manual", %{}, :client)
    Trace.end_span(h, status_code: 200)

    trace = Trace.finish()
    assert Trace.finish() == nil
    assert hd(names(trace)) == "GET /x"
    assert trace.root_span_id == root

    outer = by_name(trace, "outer")
    inner = by_name(trace, "inner")
    manual = by_name(trace, "manual")
    assert outer.parent == root and inner.parent == outer.id and manual.parent == root
    assert outer.attrs["k"] == "v" and inner.attrs["ket.cached"] == true
    assert [%{name: "point", attrs: %{"n" => 1}}] = outer.events
    assert manual.kind == :client and manual.attrs["status_code"] == 200
    assert inner.start >= outer.start and inner.end <= outer.end
    assert Enum.all?(trace.spans, &(&1.end >= &1.start))
    assert trace.span_count == 4 and trace.error_count == 0
  end

  test "a raising span is marked failed and the exception goes on" do
    start()
    assert_raise RuntimeError, fn -> Trace.span("boom", fn -> raise "x" end) end
    Trace.span("after", fn -> Trace.error("upstream 502") end)
    trace = Trace.finish()

    assert %{status: :error, message: "** (RuntimeError) x"} = by_name(trace, "boom")
    assert %{status: :error, message: "upstream 502"} = by_name(trace, "after")
    assert trace.error_count == 2
  end

  test "past max_spans, spans merge into one aggregate per (parent, name)" do
    start(max_spans: 10)
    # clamped to the 64 minimum
    for _ <- 1..100, do: Trace.span("loop", fn -> :ok end)
    trace = Trace.finish()

    assert trace.span_count <= 65
    agg = Enum.find(trace.spans, &Map.has_key?(&1.attrs, "ket.aggregate.count"))
    assert agg.name == "loop"
    assert agg.attrs["ket.aggregate.count"] == 100 - 63
    assert agg.attrs["ket.aggregate.total_ns"] >= agg.attrs["ket.aggregate.max_ns"]
    assert trace.truncated
    assert hd(trace.spans).attrs["ket.truncated"] == true
  end

  test "hot loops are one aggregate span by design" do
    start()

    Trace.span("ai.upstream", fn ->
      for _ <- 1..10_000, do: Trace.aggregate("ai.stream", 1, 1_000, 1_000)
    end)

    trace = Trace.finish()
    assert names(trace) |> Enum.count(&(&1 == "ai.stream")) == 1
    agg = by_name(trace, "ai.stream")
    assert agg.parent == by_name(trace, "ai.upstream").id
    assert agg.attrs["ket.aggregate.count"] == 10_000
    assert agg.attrs["ket.aggregate.total_ns"] == 10_000_000
    refute trace.truncated
  end

  test "attributes, values and events are capped; the trace stays within 64 KiB" do
    start(max_spans: 2048)
    big = String.duplicate("é", 600)

    Trace.span("s", fn ->
      Trace.set(for i <- 1..40, into: %{}, do: {"a#{i}", i})
      Trace.set(%{"big" => big})
      for i <- 1..20, do: Trace.event("e#{i}")
    end)

    # 32 attributes of 1 KiB each per span: the byte bound is reached after a few spans
    for i <- 1..200 do
      Trace.span("fat", fn ->
        Trace.set(for j <- 1..31, into: %{}, do: {"k#{j}", String.duplicate("x", 2000) <> "#{i}"})
      end)
    end

    trace = Trace.finish()
    s = by_name(trace, "s")
    assert map_size(s.attrs) <= 33
    assert s.attrs["ket.truncated"] == true
    assert length(s.events) == 16

    fat =
      Enum.filter(
        trace.spans,
        &(&1.name == "fat" and not Map.has_key?(&1.attrs, "ket.aggregate.count"))
      )

    assert Enum.all?(fat, fn f ->
             Enum.all?(f.attrs, fn {_, v} -> byte_size(to_string(v)) <= 1024 end)
           end)

    bytes =
      trace.spans
      |> Enum.flat_map(&Map.values(&1.attrs))
      |> Enum.map(&byte_size(to_string(&1)))
      |> Enum.sum()

    assert bytes < 2 * 65_536
    assert by_name(trace, "fat") != nil

    assert Enum.any?(
             trace.spans,
             &(&1.name == "fat" and Map.has_key?(&1.attrs, "ket.aggregate.count"))
           )
  end

  test "events of a recorded span are cleaned, capped and counted toward the byte bound" do
    start(max_spans: 2048)
    big = String.duplicate("x", 5000)

    attrs =
      Map.merge(for(j <- 1..37, into: %{}, do: {"n#{j}", j}), %{
        "a" => big,
        "b" => big,
        "c" => big
      })

    for _ <- 1..100 do
      evs = for i <- 1..20, do: %{name: "e#{i}", at: 0, attrs: attrs}
      Trace.record("rec", 0, 1, %{}, events: evs)
    end

    trace = Trace.finish()
    [first | _] = recs = Enum.filter(trace.spans, &(&1.name == "rec" and &1.events != []))
    assert length(first.events) == 16
    assert Enum.all?(first.events, &(map_size(&1.attrs) <= 32))

    assert Enum.all?(first.events, fn e ->
             Enum.all?(e.attrs, fn {_, v} -> byte_size(to_string(v)) <= 1024 end)
           end)

    # 16 events x ~3.3 KiB per span: the second span already crosses 64 KiB and is aggregated
    assert length(recs) == 1
  end

  test "handle_query never raises (telemetry would detach it)" do
    start()
    assert :ok = Trace.handle_query([], %{total_time: "odd"}, %{query: %{}}, nil)
    assert Trace.finish()
  end

  test "a cut never splits a UTF-8 character" do
    start()
    Trace.span("s", fn -> Trace.set(v: String.duplicate("€", 400)) end)
    v = by_name(Trace.finish(), "s").attrs["v"]
    assert String.valid?(v) and byte_size(v) <= 1024
  end

  test "spans of a child process come back under the span that handed out the context" do
    start()

    {parent, result} =
      Trace.span("fan_out", fn ->
        ctx = Trace.ctx()

        r =
          Task.async(fn -> Trace.child(ctx, fn -> Trace.span("in_task", fn -> :task end) end) end)
          |> Task.await()

        {hd(Process.get(:ket_trace).stack), r}
      end)

    assert result == :task
    trace = Trace.finish()
    assert by_name(trace, "in_task").parent == parent
    assert trace.late == 0
  end

  test "a child that does not answer within 5 ms is counted late and its spans are dropped" do
    start()
    _ctx = Trace.ctx()
    t0 = System.monotonic_time(:millisecond)
    trace = Trace.finish()
    assert System.monotonic_time(:millisecond) - t0 < 1_000
    assert trace.late == 1

    # its spans arriving later are dropped by the next request of the same process
    start()

    send(
      self(),
      {:ket_spans, make_ref(), [%{id: <<1::64>>, parent: nil, name: "stale", start: 0, end: 1}]}
    )

    refute "stale" in names(Trace.finish())
  end

  test "merge/1 adds spans from a reply" do
    %{root_id: root} = start()

    Trace.merge([
      %{
        id: <<7::64>>,
        parent: root,
        name: "remote",
        kind: :internal,
        start: 0,
        end: 10,
        status: :ok,
        message: nil,
        attrs: %{},
        events: []
      }
    ])

    assert %{parent: ^root} = by_name(Trace.finish(), "remote")
  end

  test "post-response work is marked and the response end noted" do
    start()
    Trace.first_byte()
    Trace.span("pre", fn -> :ok end)
    Trace.phase(:post_response)
    Trace.span("cleanup", fn -> :ok end)
    trace = Trace.finish()

    assert by_name(trace, "cleanup").attrs["ket.phase"] == "post_response"
    refute Map.has_key?(by_name(trace, "pre").attrs, "ket.phase")
    assert trace.response_end_ns != nil and trace.ttfb_ns <= trace.response_end_ns
    assert Enum.map(hd(trace.spans).events, & &1.name) == ["first_byte", "response.end"]
  end

  test "variables and the actor: the first authentication wins, the env runs the head callback once" do
    me = self()

    start(
      on_env: fn env, vars ->
        send(me, {:head, env, vars["auth.kind"]})
        {:partial, :pct}
      end
    )

    Trace.span("before", fn -> :ok end)

    Trace.actor(
      %{kind: :api_key, key_kind: :sk, key_id: "key_1", env_ids: ["env_a"]},
      "flags.list"
    )

    Trace.actor(%{kind: :member, id: "mem_1", env_ids: :all}, "other.op")
    Trace.env("env_b")
    assert_received {:head, "env_a", "sk"}
    refute_received {:head, "env_b", _}

    assert Trace.recording() == :partial
    assert Trace.start_span("ignored") == nil
    Trace.error("still noted")
    trace = Trace.finish()

    assert trace.vars["auth.kind"] == "sk" and trace.vars["auth.key_id"] == "key_1"
    assert trace.vars["request.op"] == "flags.list" and trace.vars["env.id"] == "env_a"
    assert trace.env_id == "env_a" and trace.head == :pct and trace.recording == :partial
    assert names(trace) == ["request"]
    assert trace.error_count == 1
  end

  test "a head callback can stop recording" do
    start(on_env: fn _, _ -> :off end)
    Trace.env("env_x")
    refute Trace.active?()
    assert %{recording: :off, head: :disabled} = Trace.finish()
  end
end
