defmodule Ket.TraceLinksTest do
  # 13 §15.5 (#257): the link registry, links set by their handlers, permission-checked resolution, and the
  # recorder additions instrumentation uses (finished spans, app-DB query spans, byte sums, outbound traceparent,
  # cache hits). Oban (named) and the app DB: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Tenancy, Trace, Webhooks}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Trace.Links
  alias Ket.Traces.Links, as: Resolve

  defp start, do: Trace.start(trace_id: :crypto.strong_rand_bytes(16), request_id: "req_links")

  defp by_name(trace, name), do: Enum.find(trace.spans, &(&1.name == name))

  test "the registry: every 13 §15.5 kind with a valid permission and a route; unknown kinds raise" do
    assert Links.kinds() ==
             Enum.sort(
               ~w(ai_request script_invocation agent_run crash webhook_delivery flag_explain job
                          event_batch journey_enrollment message_delivery customer_trace cloudflare_ray)
             )

    for kind <- Links.kinds() do
      %{permission: perm, route: route} = Links.get(kind)
      assert Ket.Authz.valid?(perm), kind
      assert String.starts_with?(route, "/"), kind
    end

    assert Links.href("script_invocation", "inv_1", "scr_9") ==
             "/scripts/scr_9/invocations?inv=inv_1"

    assert Links.href("ai_request", "air_1") == "/ai/requests/air_1"
    assert Links.href("nope", "x") == nil

    start()
    # a span that sets a kind the registry does not know fails (its tests catch a missing entry)
    assert_raise ArgumentError, ~r/unknown trace link kind/, fn -> Trace.link("ticket", "t_1") end
    assert_raise ArgumentError, fn -> Trace.link_ids("ticket", ["a"]) end
    Trace.finish()
  end

  test "link/3 and link_ids/2 set ket.link.* and the trace header lists each record once (≤ 32)" do
    start()
    Trace.span("ai.handle", fn -> Trace.link("ai_request", "air_1") end)
    Trace.span("script x h", fn -> Trace.link("script_invocation", "inv_1", parent: "scr_1") end)
    keys = for i <- 1..20, do: "f#{i}"
    Trace.span("flags.evaluate", fn -> Trace.link_ids("flag_explain", keys) end)
    trace = Trace.finish()

    assert %{
             "ket.link.kind" => "script_invocation",
             "ket.link.id" => "inv_1",
             "ket.link.parent" => "scr_1"
           } =
             by_name(trace, "script x h").attrs

    flags = by_name(trace, "flags.evaluate").attrs
    assert length(flags["ket.link.ids"]) == 16
    assert hd(flags["ket.link.ids"]) == "flag_explain:f1"
    assert flags["ket.link.more"] == 4

    assert ["ai_request:air_1", "script_invocation:inv_1" | flag_links] = trace.links
    assert length(flag_links) == 16
  end

  test "resolution: a caller without the kind's permission gets neither the link nor the span's ket.link.*" do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    scope = %{org_id: org.id, project_id: prj.id, env_id: env.id}

    start()
    Trace.span("ai.handle", fn -> Trace.link("ai_request", "air_1") end)
    Trace.span("script x h", fn -> Trace.link("script_invocation", "inv_1", parent: "scr_1") end)
    trace = Trace.finish()

    all = Resolve.resolve(%Actor{kind: :system}, scope, trace.links, trace.spans)

    assert [
             %{kind: "ai_request", id: "air_1", href: "/ai/requests/air_1"},
             %{kind: "script_invocation", href: "/scripts/scr_1/invocations?inv=inv_1"}
           ] = all.links

    assert by_name(%{spans: all.spans}, "ai.handle").attrs["ket.link.id"] == "air_1"

    # a member of another org opens nothing here: links omitted, attributes stripped, ids not shown
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    m = Repo.insert!(%Member{email: "x@example.com", name: "X"})
    Repo.insert!(%Membership{org_id: other.id, member_id: m.id, role: "owner"})
    outsider = %Actor{kind: :member, id: m.id, org_id: other.id}

    none = Resolve.resolve(outsider, scope, trace.links, trace.spans)
    assert none.links == []

    for s <- none.spans,
        do: refute(Enum.any?(Map.keys(s.attrs), &String.starts_with?(&1, "ket.link.")), s.name)

    # stored rows (`attributes`) keep their shape
    row = %{
      "name" => "ai.handle",
      "attributes" => %{"ket.link.kind" => "ai_request", "ket.link.id" => "air_1", "k" => 1}
    }

    assert [%{"attributes" => %{"k" => 1} = a}] =
             Resolve.resolve(outsider, scope, [], [row]).spans

    refute Map.has_key?(a, "ket.link.id")
  end

  test "a webhook event a request queues links its dispatch job and carries the request id" do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    start()

    Trace.span("ops.run flags.update", fn ->
      :ok = Webhooks.enqueue("flag.stale", env.id, %Actor{kind: :system}, %{"key" => "f"})
    end)

    trace = Trace.finish()
    span = by_name(trace, "ops.run flags.update")
    assert span.attrs["ket.link.kind"] == "job"
    [job] = Repo.all(Oban.Job)
    assert span.attrs["ket.link.id"] == Integer.to_string(job.id)
    assert job.args["request_id"] == "req_links"
  end

  test "app-DB queries of a recording process become db.query client spans with the statement template" do
    start()
    Trace.span("ops.run x", fn -> Repo.query!("SELECT 1") end)
    trace = Trace.finish()

    q = by_name(trace, "db.query")
    assert q.kind == :client
    assert q.parent == by_name(trace, "ops.run x").id
    assert q.attrs["db.query.text"] == "SELECT 1"
    assert q.attrs["db.system.name"] in ["postgresql", "sqlite"]

    # capture.db_statements off: the span stays, the statement does not
    start()
    Trace.capture(%{"db_statements" => false})
    Repo.query!("SELECT 1")
    refute Map.has_key?(by_name(Trace.finish(), "db.query").attrs, "db.query.text")
  end

  test "record/5, byte sums of aggregates, cache hits and the outbound traceparent" do
    %{root_id: root} = start()
    refute Trace.traceparent() == nil

    Trace.span("script.invoke", fn ->
      at = Trace.offset()
      id = Trace.record("bridge kv.get", at, at + 1_000, %{"error" => "not_found"}, kind: :client)
      assert is_binary(id)
      [_, _, span, "01"] = String.split(Trace.traceparent(), "-")
      refute span == Base.encode16(root, case: :lower)
    end)

    for b <- [10, 20, 30], do: Trace.aggregate("ai.stream", 1, 5, 5, %{"ket.bytes" => b})
    Trace.span("flags.snapshot", fn -> Trace.cache_hit("flags_snapshot") end)
    trace = Trace.finish()

    bridge = by_name(trace, "bridge kv.get")
    assert bridge.status == :error and bridge.message == "not_found"
    assert bridge.parent == by_name(trace, "script.invoke").id
    assert bridge.end - bridge.start == 1_000

    assert %{"ket.aggregate.count" => 3, "ket.bytes" => 60} = by_name(trace, "ai.stream").attrs
    assert by_name(trace, "flags.snapshot").attrs["ket.cached"] == true
    assert trace.vars["cache.hits"] == ["flags_snapshot"]
    assert Trace.traceparent() == nil
  end
end
