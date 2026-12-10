defmodule Ket.Scripts.ScratchTest do
  # The scratchpad (03 §22) through the Ops, Ket.Scripts.Scratch.Run, Runtime.invoke and the real bridge, against a
  # stand-in workerd that calls the bridge like the shim does (live log.flush, then the ops listed in the run's
  # args). The bundler is a stand-in too (no esbuild). Node-global state (bridge, runtime tables): not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Scripts.{Bridge, Runtime, Scratch}
  alias Ket.Scripts.Bridge.Dispatch
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  defmodule Bundler do
    @moduledoc false
    def scratch_bundle("fail" <> _, _lang),
      do:
        {:error, [%{"source" => "esbuild", "severity" => "error", "message" => "Expected \";\""}]}

    def scratch_bundle(src, lang),
      do:
        {:ok,
         %{"mainModule" => "__ket_main.js", "modules" => %{"script.js" => src}, "lang" => lang}}
  end

  defmodule TestOps do
    @moduledoc false
    def write(_call, args), do: {:ok, %{"wrote" => args}}
    def read(_call, _args), do: {:ok, %{"read" => true, "email" => "a@b.c"}}
  end

  defmodule Standin do
    @moduledoc false
    # args.sleep: wait first (a run to cancel); args.calls: [[op, args]] bridge calls; args.throw: fail
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      ctx = Jason.decode!(body)["ctx"]
      [inv] = get_req_header(conn, "ket-invocation")
      [hook] = get_req_header(conn, "ket-hook")
      args = get_in(ctx, ["scratch", "args"]) || %{}
      if ms = args["sleep"], do: Process.sleep(ms)
      line = %{"ts" => 1, "lvl" => "info", "msg" => "hello token=abc123secret"}
      attrs = %{"user" => %{"api_key" => "sk_live_abcdef123456"}, "n" => 1}
      bridge(inv, "log.flush", %{"lines" => [Map.put(line, "attrs", attrs)]})
      answers = for [op, a] <- args["calls"] || [], do: bridge(inv, op, a)
      logs = [line, %{"ts" => 2, "lvl" => "warn", "msg" => "not flushed"}]

      reply =
        if args["throw"],
          do: %{error: %{name: "RangeError", message: "boom"}, effects: [], logs: logs},
          else: %{
            result: %{
              "hook" => hook,
              "answers" => answers,
              "context" => get_in(ctx, ["scratch", "context"]),
              "tz" => get_in(ctx, ["project", "timezone"])
            },
            effects: [],
            logs: logs,
            bridge: %{calls: length(answers) + 1, us: 5}
          }

      send_resp(conn, 200, Jason.encode!(reply))
    end

    defp bridge(inv, op, args) do
      {:ok, resp} =
        Finch.build(
          :post,
          "http://bridge/bridge/v1/" <> op,
          [{"content-type", "application/json"}, {"ket-invocation", inv}],
          Jason.encode!(%{args: args}),
          unix_socket: Application.fetch_env!(:ket, :scratch_test_sock)
        )
        |> Finch.request(Ket.Scripts.ScratchTest.Finch)

      Jason.decode!(resp.body)
    end
  end

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-scr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    sock = Path.join(dir, "bridge.sock")
    start_supervised!({Bridge, sock: sock})
    wd = Path.join(dir, "wd.sock")

    start_supervised!(
      {Bandit,
       plug: Standin,
       ip: {:local, wd},
       port: 0,
       startup_log: false,
       thousand_island_options: [shutdown_timeout: 100]}
    )

    start_supervised!({Finch, name: Runtime.Finch})
    start_supervised!({Finch, name: __MODULE__.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:sandbox, 0}, self(), wd, "boot", :ready, 0})

    unless Process.whereis(Scratch.Sup),
      do: start_supervised!({DynamicSupervisor, name: Scratch.Sup, strategy: :one_for_one})

    unless Process.whereis(Scratch.Tasks),
      do: start_supervised!({Task.Supervisor, name: Scratch.Tasks})

    Application.put_env(:ket, :scratch_test_sock, sock)
    Application.put_env(:ket, Scratch, bundler: Bundler)

    Application.put_env(:ket, :bridge_ops, %{
      "test.write" => {"users:write", {TestOps, :write}},
      "test.read" => {"users:read", {TestOps, :read}}
    })

    on_exit(fn ->
      for k <- [:scratch_test_sock, Scratch, :bridge_ops], do: Application.delete_env(:ket, k)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    {:ok, prj} =
      Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App", timezone: "Europe/Rome"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "prod",
        kind: :production
      })

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    actor = fn role ->
      m = Repo.insert!(%Member{email: "#{role}@b.c"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{
      org: org,
      prj: prj,
      env: env,
      prod: prod,
      owner_m: owner,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id},
      viewer: actor.("viewer"),
      dev: actor.("developer")
    }
  end

  defp run!(c, actor, input, env \\ nil) do
    params = Map.merge(%{"env_id" => (env || c.env).id, "source" => "return 1"}, input)
    {:ok, %{run_id: run}} = Ops.run("scripts.scratch_run", actor, params)
    run
  end

  # every event of the run, in order, until done (subscribed: no polling)
  defp events(c, actor, run, env \\ nil) do
    params = %{"env_id" => (env || c.env).id, "run_id" => run}
    {:ok, page} = Ops.run("scripts.scratch_stream", actor, params, subscribe: true)
    if page.done, do: page.events, else: page.events ++ rest(run)
  end

  defp rest(run) do
    receive do
      {:ket_scratch_event, ^run, %{event: "done"} = ev} -> [ev]
      {:ket_scratch_event, ^run, ev} -> [ev | rest(run)]
    after
      5_000 -> flunk("no done event")
    end
  end

  defp kinds(evs), do: Enum.map(evs, & &1.event)
  defp done(evs), do: List.last(evs).data

  test "a read-only run: live logs, each bridge call, writes refused, loads as the caller, one audit row",
       c do
    calls = [
      ["test.read", %{}],
      ["test.write", %{"x" => 1}],
      ["scratchpad.load", %{"kind" => "flag", "id" => "nope"}]
    ]

    run =
      run!(c, c.owner, %{
        "source" => "const f = await utils.scratchpad.flag(\"nope\");",
        "args" => %{"calls" => calls},
        "context" => %{"kind" => "user", "id" => "usr_1"}
      })

    evs = events(c, c.owner, run)
    assert kinds(evs) == ~w(log call call call log result done)
    assert Enum.map(evs, & &1.id) == Enum.to_list(1..7)

    [live, read, write, load, late, result, _] = evs

    # each event carries its µs since the run began (the console's "+12 ms"); a log line's comes from when the
    # script logged it (the stand-in's ts 1 and 2 are long before the run, so 0), the rest count up from the run
    assert Enum.all?(evs, &(is_integer(&1.t_us) and &1.t_us >= 0))
    assert live.t_us == 0 and late.t_us == 0
    server = Enum.map([read, write, load, result, List.last(evs)], & &1.t_us)
    assert server == Enum.sort(server) and List.last(server) > 0
    # the shim's flushed line, redacted; the response's lines it did not flush come after
    assert live.data.message == "hello token=[redacted]"
    assert live.data.attrs == %{"user" => %{"api_key" => "[redacted]"}, "n" => 1}
    assert late.data == %{level: "warn", message: "not flushed", at: 2}
    assert %{op: "test.read", status: "ok"} = read.data
    assert %{op: "test.write", status: "forbidden_capability", args: ~s({"x":1})} = write.data
    assert %{op: "scratchpad.load", status: "not_found"} = load.data

    assert %{"hook" => "scratch", "tz" => "Europe/Rome", "context" => ctx, "answers" => [r, w, _]} =
             result.data.value

    assert ctx == %{"kind" => "user", "id" => "usr_1"}
    assert r["data"] == %{"read" => true, "email" => "a@b.c"}
    assert w["details"]["reason"] == "scratch_read_only"
    assert %{status: "ok", bridge_calls: 4, dropped: 0} = done(evs)

    # nothing but the audit row
    assert [row] = Ket.Audit.recent(c.org.id, [ops: ["read:scripts.scratch_run"]], 10)
    assert row.actor_id == c.owner.id and row.env_id == c.env.id
    assert row.changes["run_id"] == [nil, run]
    assert row.changes["allow_writes"] == [nil, false]
    refute Map.has_key?(row.changes, "source")
    assert Ket.Audit.recent(c.org.id, [ops: ["bridge:test.write"]], 10) == []
    assert Repo.aggregate(Ket.Scripts.Version, :count) == 0

    # the buffer answers pollers too, after a given id
    assert {:ok, %{done: true, status: "ok", events: [%{id: 6}, %{id: 7}], next: 7}} =
             Ops.run("scripts.scratch_stream", c.owner, %{
               "env_id" => c.env.id,
               "run_id" => run,
               "after" => 5
             })
  end

  test "allow_writes: writes run as the caller and are audited via scratchpad; production needs confirm",
       c do
    # the developer lacks pii:read: PII-tagged values the bridge answers are masked (OD-26)
    {:ok, _, _} = Ket.Events.update_property(c.prj.id, "email", %{pii: "hash"})
    calls = [["test.write", %{}], ["test.read", %{}]]
    run = run!(c, c.dev, %{"allow_writes" => true, "args" => %{"calls" => calls}})
    evs = events(c, c.dev, run)

    assert [%{data: %{op: "test.write", status: "ok"}}, %{data: %{op: "test.read"}}] =
             Enum.filter(evs, &(&1.event == "call"))

    assert %{"answers" => [_, %{"data" => %{"email" => "[pii]", "read" => true}}]} =
             Enum.find(evs, &(&1.event == "result")).data.value

    assert [row] = Ket.Audit.recent(c.org.id, [ops: ["bridge:test.write"]], 10)
    assert row.actor_id == c.dev.id and row.via == "scratchpad" and row.request_id == run
    assert row.resource_id == run

    params = %{"env_id" => c.prod.id, "source" => "return 1", "allow_writes" => true}

    assert {:error, %{code: :confirmation_required}} =
             Ops.run("scripts.scratch_run", c.owner, params)

    assert {:ok, %{read_only: false}} =
             Ops.run("scripts.scratch_run", c.owner, Map.put(params, "confirm", true))

    # read-only runs in production need no confirmation
    assert {:ok, %{read_only: true}} =
             Ops.run("scripts.scratch_run", c.owner, Map.delete(params, "allow_writes"))
  end

  test "a model: allow_writes needs an approved card in any env, results are always PII-masked",
       c do
    model = %{c.owner | via: :mcp}
    params = %{"env_id" => c.env.id, "source" => "return 1", "allow_writes" => true}

    assert {:error, %{code: :confirmation_required}} =
             Ops.run("scripts.scratch_run", model, Map.put(params, "confirm", true))

    assert {:ok, %{read_only: false}} =
             Ops.run("scripts.scratch_run", model, params,
               proposal: %{id: "prp_test", op: "scripts.scratch_run"}
             )

    # the owner holds pii:read, the model acting for it still sees masked values (07 §5.14)
    {:ok, _, _} = Ket.Events.update_property(c.prj.id, "email", %{pii: "hash"})
    run = run!(c, model, %{"args" => %{"calls" => [["test.read", %{}]]}})

    assert %{"answers" => [%{"data" => %{"email" => "[pii]"}}]} =
             Enum.find(events(c, model, run), &(&1.event == "result")).data.value
  end

  test "the ceiling is the caller's permissions in the environment", c do
    target = %{org_id: c.org.id, project_id: c.prj.id, env_id: c.env.id}
    owner = Scratch.ceiling(c.owner, target)
    viewer = Scratch.ceiling(c.viewer, target)

    assert Enum.all?(
             ~w(users:write kv:write policies:write secrets:read connectors:write),
             &(&1 in owner)
           )

    assert Enum.all?(
             ~w(users:read kv:read flags:read policies:read events:read metrics:read),
             &(&1 in viewer)
           )

    refute Enum.any?(viewer, &String.ends_with?(&1, ":write"))
    refute "secrets:read" in viewer

    # a viewer may not run scratches at all (scripts:write)
    assert {:error, %{code: :forbidden}} =
             Ops.run("scripts.scratch_run", c.viewer, %{"env_id" => c.env.id, "source" => "1"})

    # utils.scratchpad is the scratch entrypoint's alone
    call = %{
      inv: "inv_x",
      capabilities: owner,
      variant: :sync,
      env_id: c.env.id,
      project_id: c.prj.id,
      org_id: c.org.id,
      scv_id: "scv_x"
    }

    assert {:error, :forbidden_capability, _, %{reason: "not_scratch"}} =
             Dispatch.run(call, "scratchpad.load", %{"kind" => "user", "id" => "usr_1"})
  end

  test "a build failure and a throw end the run with error events", c do
    evs = events(c, c.owner, run!(c, c.owner, %{"source" => "fail here"}))
    assert kinds(evs) == ~w(error done)
    assert %{name: "BuildError", message: "Expected \";\""} = hd(evs).data
    assert done(evs).status == "build_failed"

    evs = events(c, c.owner, run!(c, c.owner, %{"args" => %{"throw" => true}}))
    assert kinds(evs) == ~w(log log error done)
    assert Enum.at(evs, 2).data.name == "RangeError"
    assert done(evs).status == "error"
  end

  test "runs are their starter's: others get not_found, at most 3 at once, cancel ends one at once",
       c do
    slow = %{"args" => %{"sleep" => 2_000}}
    runs = for _ <- 1..3, do: run!(c, c.owner, slow)

    assert {:error, %{code: :rate_limited}} =
             Ops.run("scripts.scratch_run", c.owner, %{"env_id" => c.env.id, "source" => "1"})

    [a | _] = runs

    for actor <- [c.dev],
        name <- ["scripts.scratch_stream", "scripts.scratch_cancel"],
        do:
          assert(
            {:error, %{code: :not_found}} =
              Ops.run(name, actor, %{"env_id" => c.env.id, "run_id" => a})
          )

    # the right run in another environment is not found either
    assert {:error, %{code: :not_found}} =
             Ops.run("scripts.scratch_stream", c.owner, %{"env_id" => c.prod.id, "run_id" => a})

    for r <- runs do
      assert {:ok, %{status: "cancelled", done: true}} =
               Ops.run("scripts.scratch_cancel", c.owner, %{"env_id" => c.env.id, "run_id" => r})
    end

    assert done(events(c, c.owner, a)).status == "cancelled"

    assert [_] =
             Ket.Audit.recent(c.org.id, [ops: ["scripts.scratch_cancel"], resource_id: nil], 1)

    # cancelled runs no longer count
    assert {:ok, _} =
             Ops.run("scripts.scratch_run", c.owner, %{"env_id" => c.env.id, "source" => "1"})
  end

  test "the SSE route streams the events and resumes after Last-Event-ID", c do
    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]},
        id: :api
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, pat, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: c.org.id,
        member_id: c.owner.id,
        name: "p",
        expires_at: exp
      })

    run = run!(c, c.owner, %{"args" => %{"calls" => [["test.read", %{}]]}})
    path = "/api/v1/environments/#{c.env.id}/scratch_runs/#{run}/stream"

    frames = sse(port, path, [{"authorization", "Bearer " <> pat}])
    assert ["retry" | evs] = frames
    assert Enum.map(evs, & &1["event"]) == ~w(log call log result done)
    assert Enum.map(evs, & &1["id"]) == ~w(1 2 3 4 5)

    assert %{"event" => "result", "data" => %{"data" => %{"value" => %{"hook" => "scratch"}}}} =
             Enum.at(evs, 3)

    resumed = sse(port, path, [{"authorization", "Bearer " <> pat}, {"last-event-id", "3"}])
    assert Enum.map(tl(resumed), & &1["id"]) == ~w(4 5)

    # without accept: text/event-stream, the same route answers the page as JSON
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)

    {:ok, conn, _} =
      Mint.HTTP.request(
        conn,
        "GET",
        path <> "?after=4",
        [{"authorization", "Bearer " <> pat}],
        nil
      )

    {status, body} = recv_all(conn, nil, "")
    assert status == 200
    assert %{"done" => true, "events" => [%{"id" => 5, "event" => "done"}]} = Jason.decode!(body)
  end

  defp sse(port, path, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)

    {:ok, conn, _} =
      Mint.HTTP.request(conn, "GET", path, [{"accept", "text/event-stream"} | headers], nil)

    {200, body} = recv_all(conn, nil, "")

    body
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn
      "retry: " <> _ ->
        "retry"

      block ->
        block
        |> String.split("\n")
        |> Map.new(fn line ->
          [k, v] = String.split(line, ": ", parts: 2)
          {k, if(k == "data", do: Jason.decode!(v), else: v)}
        end)
    end)
  end

  # the stream ends after `done`, so the whole body arrives
  defp recv_all(conn, status, buf) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 5_000)

    {status, buf, done} =
      Enum.reduce(responses, {status, buf, false}, fn
        {:status, _, s}, {_, b, d} -> {s, b, d}
        {:data, _, data}, {s, b, d} -> {s, b <> data, d}
        {:done, _}, {s, b, _} -> {s, b, true}
        _, acc -> acc
      end)

    if done, do: {status, buf}, else: recv_all(conn, status, buf)
  end
end
