defmodule Ket.Peering.PushTest do
  # Edge to central (21 §9.4, #412): forward rules of one instance send events, traces, logs, metrics and incidents to
  # another over a real WAL and real HTTP. An outage inside `max_lag` loses nothing and a lost answer doubles
  # nothing; the receiving share's filter, rate and environment decide there. The WAL, the forwarder group and the
  # peer's app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ket.Test.PeerWorld,
    only: [events: 2, handshake: 1, spans: 1, logs: 1, gauges: 1, update_share: 2, run: 4]

  import Plug.Test, only: [conn: 3]

  alias Ket.{AlertRules, Keys}
  alias Ket.AlertRules.Incident
  alias Ket.Ingest.WAL.{Disk, Group, Log}
  alias Ket.Otel.{Forward, Series}
  alias Ket.Peering.{Instance, Remote}
  alias Ket.Test.{PeerInstance, PeerWorld}

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    ingest = Application.get_env(:ket, :ingest)
    c = PeerWorld.world(%{"data_kinds" => ["flags"]})
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :wal, Disk))
    on_exit(fn -> Application.put_env(:ket, :ingest, ingest) end)

    log = [
      dir: dir,
      disk_free: fn _ -> nil end,
      consumers: [:otel_forward],
      budgeted: [otel_forward: 1_000_000_000]
    ]

    start_supervised!(Supervisor.child_spec({Log, log}, restart: :temporary))
    if Process.whereis(Series), do: Series.reset(), else: start_supervised!(Series)
    clock = start_supervised!({Agent, fn -> 0 end})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.local.org, env_id: c.local.env, name: "sk"})
    c = Map.merge(c, %{clock: clock, sk: sk, now: System.os_time(:millisecond)})
    push(c, Map.new(~w(events traces logs metrics alerts), &{&1, %{}}))
    c
  end

  # what the share takes, all of it into the remote environment
  defp push(c, kinds) do
    :ok =
      update_share(c, %{
        "push" => Map.new(kinds, fn {k, v} -> {k, Map.put(v, "env_id", c.remote.env)} end)
      })

    handshake(c)
  end

  defp rule!(c, signals, extra \\ %{}) do
    input =
      Map.merge(
        %{
          "destination" => "partner",
          "name" => "to central",
          "signals" => signals,
          "batch" => %{"max_delay_ms" => 0}
        },
        extra
      )

    {:ok, r} = run(c, :local, "forward_rules.create", input)
    r
  end

  defp forwarding(c) do
    {:otel_forward, spec, _cap} =
      Forward.consumer([],
        check_ms: :infinity,
        now: fn -> System.os_time(:millisecond) + Agent.get(c.clock, & &1) end,
        worker: [poll_ms: 10, report_ms: 3_600_000, backoff_ms: 20, max_wait_ms: 100]
      )

    start_supervised!(spec)
    Group.check(Forward)
  end

  defp post(c, signal, body) do
    conn =
      conn(:post, "/otlp/v1/#{signal}", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.sk)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
  end

  # what the remote environment has in the log
  defp stored(c) do
    {:ok, records, :eof} = Log.read_range(:start, :end, 10_000, :infinity, c.remote.env)
    Enum.flat_map(records, &elem(&1, 2))
  end

  defp stored_events(c), do: for({ev, cols} <- stored(c), is_tuple(ev), do: {ev, cols})

  defp uuids(c),
    do: for({ev, _} <- stored_events(c), do: ev |> elem(7) |> Ecto.UUID.load!()) |> Enum.sort()

  defp items(c, kind), do: for({^kind, cols} <- stored(c), do: cols)

  defp wait(fun, left \\ 500) do
    cond do
      fun.() -> :ok
      left == 0 -> flunk("not within 10 s")
      true -> Process.sleep(20) && wait(fun, left - 1)
    end
  end

  defp calls(c, path), do: c.peer |> PeerInstance.calls() |> Enum.count(&(&1.path == path))
  defp batches(c), do: calls(c, "/i/v1/batch")

  test "events, traces, logs and metrics arrive with their source, in the environment of the share",
       c do
    rule!(c, ~w(events traces logs metrics))
    forwarding(c)

    [e] =
      events(c.local.env, [
        %{
          "event" => "buy",
          "app_user_id" => "u1",
          "properties" => %{"plan" => "pro"},
          "set" => %{"tier" => "a"}
        }
      ])

    post(c, :traces, spans([{"a1", "1", "edge", %{"k" => "v"}, c.now}]))
    post(c, :logs, logs([{"edge", "hello", %{}, c.now}]))
    post(c, :metrics, gauges([{"edge", "queue", %{}, 1.0, c.now}]))

    wait(fn ->
      stored_events(c) != [] and
        Enum.all?(~w(otel_span otel_log otel_metric)a, &(items(c, &1) != []))
    end)

    assert [{ev, _}] = stored_events(c)
    assert elem(ev, 0) == "buy" and elem(ev, 3) == "u1"
    assert Ecto.UUID.load!(elem(ev, 7)) == e["uuid"]
    props = elem(ev, 8) |> then(&if(is_binary(&1), do: Jason.decode!(&1), else: &1))
    assert %{"plan" => "pro", "$peer_via" => [via]} = props
    assert via == c.local.env

    name = Instance.name()

    for kind <- ~w(otel_span otel_log otel_metric)a do
      assert [%{source: source}] = items(c, kind)
      assert source == "peer:" <> name, "#{kind}: #{source}"
    end
  end

  test "an outage within max_lag loses nothing, and a lost answer writes nothing twice", c do
    rule!(c, ~w(events traces))
    forwarding(c)
    PeerInstance.down(c.peer, :refuse)

    sent =
      for i <- 1..5,
          do: hd(events(c.local.env, [%{"event" => "e#{i}", "app_user_id" => "u#{i}"}]))

    for i <- 1..5, do: post(c, :traces, spans([{"a#{i}", "#{i}", "edge", %{}, c.now}]))
    wait(fn -> batches(c) > 0 and calls(c, "/otlp/v1/traces") > 0 end)

    # ten minutes without the uplink; the limit is fifteen
    Agent.update(c.clock, &(&1 + 1000))
    Group.check(Forward)
    Agent.update(c.clock, &(&1 + 600_000))
    Group.check(Forward)
    assert stored(c) == []

    # the peer is back, but its first answers do not arrive
    before = batches(c)
    PeerInstance.down(c.peer, :lose)
    wait(fn -> batches(c) >= before + 2 end)
    PeerInstance.down(c.peer, false)

    want = sent |> Enum.map(& &1["uuid"]) |> Enum.sort()

    wait(fn ->
      Enum.uniq(uuids(c)) == want and
        length(Enum.uniq_by(items(c, :otel_span), & &1.span_id)) == 5
    end)

    assert uuids(c) == want
  end

  test "the share's filter, kinds and pinned peer decide; what comes back does not go round", c do
    push(c, %{
      "events" => %{"filter" => ~s(event.name != "secret" && props.plan == "pro")},
      "logs" => %{"filter" => ~s(row.service_name == "edge")}
    })

    # the rule may only name what the share takes
    assert {:error, %{code: :invalid_input}} =
             run(c, :local, "forward_rules.create", %{
               "destination" => "partner",
               "name" => "x",
               "signals" => ["traces"]
             })

    rule!(c, ~w(events logs))
    forwarding(c)

    events(c.local.env, [
      %{"event" => "secret", "properties" => %{"plan" => "pro"}},
      %{"event" => "view", "properties" => %{"plan" => "free"}},
      %{"event" => "view", "properties" => %{"plan" => "pro"}},
      # it was here before
      %{"event" => "loop", "properties" => %{"plan" => "pro", "$peer_via" => [c.local.env]}}
    ])

    post(c, :logs, logs([{"other", "no", %{}, c.now}, {"edge", "yes", %{}, c.now}]))
    wait(fn -> stored_events(c) != [] and items(c, :otel_log) != [] end)
    assert [{ev, _}] = stored_events(c)
    assert elem(ev, 0) == "view"
    assert [%{body: "yes"}] = items(c, :otel_log)

    # the key alone: another instance, a kind the share does not take, no share
    send_as = fn path, body, headers ->
      Enum.reduce(headers, conn(:post, path, Jason.encode!(body)), fn {k, v}, conn ->
        Plug.Conn.put_req_header(conn, k, v)
      end)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
      |> Map.fetch!(:status)
    end

    key = {"authorization", "Bearer " <> c.key}
    me = {"ket-peer-instance", Instance.id()}

    batch = %{
      "events" => [
        %{"event" => "view", "anonymous_id" => "a", "properties" => %{"plan" => "pro"}}
      ]
    }

    assert send_as.("/i/v1/batch", batch, [key, me]) == 200

    assert send_as.("/i/v1/batch", batch, [key, {"ket-peer-instance", Ecto.UUID.generate()}]) ==
             409

    assert send_as.("/i/v1/batch", batch, [key]) == 409
    assert send_as.("/otlp/v1/traces", spans([{"a", "1", "x", %{}, c.now}]), [key, me]) == 403
    assert send_as.("/i/v1/batch", batch, [{"authorization", "Bearer ket_shr_nope"}, me]) == 401
  end

  test "an incident opens, counts and resolves there under one key", c do
    push(c, %{"alerts" => %{"filter" => ~s(alert.severity == "critical")}})
    rule!(c, ["alerts"])
    forwarding(c)

    open = fn key, severity ->
      {:ok, i} =
        AlertRules.open_external(%{
          source: "ket_rule",
          org_id: c.local.org,
          project_id: c.local.project,
          env_id: c.local.env,
          dedup_key: key,
          title: "Checkout errors",
          severity: severity,
          summary: "above 5 %",
          labels: %{"service" => "checkout"}
        })

      i
    end

    there = fn ->
      Repo.all(from i in Incident, where: i.org_id == ^c.remote.org and i.source == "ket_peer")
    end

    open.("low", "warning")
    i = open.("k1", "critical")
    wait(fn -> there.() != [] end)

    assert [%{state: :firing, title: "Checkout errors", severity: "critical", env_id: env} = got] =
             there.()

    assert env == c.remote.env
    assert %{"service" => "checkout", "ket_peer" => _} = got.labels
    # by the share: two peers may have one name
    assert String.starts_with?(got.dedup_key, "peer:#{c.share}:")

    AlertRules.close_external(c.local.org, "ket_rule", i.dedup_key)
    wait(fn -> match?([%{state: :resolved}], there.()) end)

    # a share without the kind says which one is missing
    push(c, %{"events" => %{}})

    assert {:error, e} =
             Remote.post(PeerWorld.inst(c), "alerts_push", %{
               id: "x",
               title: "t",
               status: "firing"
             })

    assert e.details.remote_details["reason"] == "push"
  end

  test "a rule cannot sample incidents or send raw events", c do
    create = fn d ->
      run(
        c,
        :local,
        "forward_rules.create",
        Map.merge(
          %{"destination" => "partner", "name" => "x", "signals" => ["events", "alerts"]},
          d
        )
      )
    end

    assert {:error, %{code: :invalid_input} = e} = create.(%{"sample_pct" => 50})
    assert inspect(e) =~ "alerts"
    assert {:error, %{code: :invalid_input} = e} = create.(%{"pii" => %{"mode" => "raw"}})
    assert inspect(e) =~ "events"
  end
end
