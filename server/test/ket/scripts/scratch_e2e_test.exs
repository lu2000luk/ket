defmodule Ket.Scripts.ScratchE2ETest do
  # A scratch run (03 §22) for real: Build.scratch_bundle/2 (esbuild), the vendored shim's `scratch` entrypoint
  # and the host on a sandbox workerd process, the bridge, the live log stream. Needs esbuild and workerd (the dev
  # image has both; excluded otherwise).
  use Ket.RepoCase, async: false

  @moduletag :workerd
  @moduletag :esbuild

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Scripts.Runtime
  alias Ket.Tenancy.{Member, Membership}

  setup do
    root = Path.join(System.tmp_dir!(), "ket-scratch-e2e-#{System.unique_integer([:positive])}")
    dir = Path.join(root, "rt")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :proc, :ready],
      fn _, _, _, _ -> send(me, :proc_ready) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    env =
      Map.merge(
        %{
          "KET_WORKERD_PROCS" => "1",
          "KET_SCRIPTS_SANDBOX_PROCS" => "1",
          "KET_WORKERD_MODE" => "nocgroup"
        },
        Map.take(System.get_env(), ["KET_WORKERD_BIN"])
      )

    {:ok, boot} = Ket.Config.from_env(env)
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    m = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    %{env: env, owner: %Actor{kind: :member, id: m.id, org_id: org.id}}
  end

  defp run(c, input) do
    params = Map.put(input, "env_id", c.env.id)
    {:ok, %{run_id: run}} = Ops.run("scripts.scratch_run", c.owner, params)
    stream = %{"env_id" => c.env.id, "run_id" => run}
    {:ok, page} = Ops.run("scripts.scratch_stream", c.owner, stream, subscribe: true)
    if page.done, do: page.events, else: page.events ++ rest(run)
  end

  defp rest(run) do
    receive do
      {:ket_scratch_event, ^run, %{event: "done"} = ev} -> [ev]
      {:ket_scratch_event, ^run, ev} -> [ev | rest(run)]
    after
      15_000 -> flunk("no done event")
    end
  end

  test "top-level await and return, console lines live, a load as the caller, the result", c do
    source = """
    const label = (s: string): string => "v:" + s;
    console.log("hi", { n: 1 });
    let caught: string | null = null;
    try {
      await utils.scratchpad.flag("nope");
    } catch (e) {
      caught = (e as Ket.KetError).code;
    }
    return { n: label(String(1 + 1)), ctx: await utils.scratchpad.current(), caught, args: utils.scratchpad.args() };
    """

    evs = run(c, %{"source" => source, "args" => [1]})
    assert Enum.map(evs, & &1.event) == ~w(log call result done), inspect(evs)
    [log, call, result, done] = evs
    assert %{level: "info", message: ~s(hi {"n":1})} = log.data
    assert %{op: "scratchpad.load", status: "not_found"} = call.data

    assert result.data.value == %{
             "n" => "v:2",
             "ctx" => nil,
             "caught" => "not_found",
             "args" => [1]
           }

    assert done.data.status == "ok"
  end

  test "a syntax error is a build failure; a throw is the run's error", c do
    evs = run(c, %{"source" => "return (", "lang" => "js"})
    assert Enum.map(evs, & &1.event) == ~w(error done)
    assert hd(evs).data.name == "BuildError" and hd(evs).data.diagnostics != []
    assert List.last(evs).data.status == "build_failed"

    evs = run(c, %{"source" => "throw new RangeError(\"boom\");"})

    assert [%{event: "error", data: %{name: "RangeError", message: "boom"}}, %{event: "done"}] =
             evs
  end

  # 08 §13 agent helpers: the agent reads its run with wait_ms (no polling), and the scratchpad streams it as the
  # member it acts for
  test "an agent's run: wait_ms answers once it is done, and its member reads it too", c do
    agent = %Actor{kind: :agent, id: "agr_1", org_id: c.owner.org_id, on_behalf_of: c.owner.id}
    params = %{"env_id" => c.env.id, "source" => "console.log(\"a\");
return 41 + 1;"}
    {:ok, %{run_id: run}} = Ops.run("scripts.scratch_run", agent, params)
    stream = %{"env_id" => c.env.id, "run_id" => run, "wait_ms" => 15_000}

    {:ok, page} = Ops.run("scripts.scratch_stream", agent, stream)
    assert page.done
    assert Enum.map(page.events, & &1.event) == ~w(log result done)
    assert Enum.at(page.events, 1).data.value == 42

    {:ok, mine} = Ops.run("scripts.scratch_stream", c.owner, Map.delete(stream, "wait_ms"))
    assert mine.events == page.events
  end
end
