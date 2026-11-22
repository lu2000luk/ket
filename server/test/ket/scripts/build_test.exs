defmodule Ket.Scripts.BuildTest do
  # The whole pipeline (03 §9.2, §9.3) for real: esbuild, the TS 7 tsc when installed, npm imports from a local fake
  # esm.sh, manifest extraction on a sandbox workerd process, then deploy, invoke through the bridge-served bundle,
  # and rollback. Needs esbuild and workerd (the dev image has both; excluded otherwise).
  use Ket.RepoCase, async: false

  @moduletag :workerd
  @moduletag :esbuild

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Scripts.{Build, Dispatch, Runtime, Store, Version}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeEsm

  @script """
  import { nanoid } from "nanoid";
  import pad from "left-pad";
  import { label } from "./lib/label.ts";

  capabilities({ kv: "write" });
  crash.report = (ctx) => label(nanoid() + pad("7", 3, "0"));
  events.event("signup").trigger.background = hook({ priority: 3 }, async () => {});
  schedules.cron("nightly", "0 3 * * *").run = async () => {};
  """

  setup do
    root = Path.join(System.tmp_dir!(), "ket-build-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: root)
    esm = start_supervised!(FakeEsm.child_spec())
    boot = Application.fetch_env!(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :esm_url, FakeEsm.base_url(esm)))

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    start_runtime(root)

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
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "admin"})
    admin = %Actor{kind: :member, id: m.id, org_id: org.id}

    {:ok, _} =
      Ops.run("scripts.create", admin, %{project_id: prj.id, slug: "app-hooks", name: "Hooks"})

    %{prj: prj, env: env, admin: admin}
  end

  defp start_runtime(root) do
    dir = Path.join(root, "rt")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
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
  end

  defp files(extra \\ %{}),
    do:
      Map.merge(
        %{
          "index.ts" => @script,
          "lib/label.ts" => ~s|export const label = (s: string): string => "v1:" + s;\n|
        },
        extra
      )

  defp create(c, files, extra \\ %{}) do
    {:ok, %{id: id, status: :building}} =
      Ops.run(
        "script_versions.create",
        c.admin,
        Map.merge(
          %{
            project_id: c.prj.id,
            script_id: "app-hooks",
            files: files,
            package_json: %{"dependencies" => %{"left-pad" => "^1"}}
          },
          extra
        )
      )

    :ok = Build.await(id, 60_000)
    {:ok, v} = Store.get_version(c.prj.id, id)
    v
  end

  defp invoke(env, v) do
    Runtime.invoke(
      Version.version_key(v, env.id),
      "crash.report",
      %{
        v: 1,
        env: env.id,
        ctx: %{user: %{id: "usr_1"}, project: %{timezone: "UTC"}},
        config: %{v: 1, vars: %{}, models: [], clients: []}
      },
      deadline_ms: 5_000
    )
  end

  test "build, deploy, invoke, a second version, rollback; a locked rebuild is byte-identical",
       c do
    v1 = create(c, files())
    assert v1.status == :ready, inspect(v1.diagnostics)
    assert v1.number == 1
    assert v1.bundle_bytes > 0 and byte_size(v1.bundle_sha256) == 32
    assert v1.manifest["capabilities"] == %{"kv" => "write"}

    assert v1.manifest["schedules"] == [
             %{"name" => "nightly", "cron" => "0 3 * * *", "tz" => "UTC"}
           ]

    assert Enum.sort(Enum.map(v1.manifest["hooks"], & &1["id"])) ==
             ["crash.report", "events.trigger.background:signup", "schedules.cron:nightly"]

    assert v1.deps["nanoid"]["version"] == "5.1.6"
    assert v1.deps["left-pad"]["version"] == "1.3.0" and v1.deps["left-pad"]["range"] == "^1"
    assert Enum.all?(v1.deps["nanoid"]["files"], fn {_, sha} -> sha =~ ~r/^[0-9a-f]{64}$/ end)

    assert [
             %{hook_id: "crash.report"},
             %{hook_id: "events.trigger.background:signup", priority: 3},
             _
           ] = Store.hooks(v1.id)

    {:ok, %{deployment: d1}} =
      Ops.run("scripts.deploy", c.admin, %{
        env_id: c.env.id,
        script_id: "app-hooks",
        version_id: v1.id
      })

    assert [%{stable: %{deployment_id: dpl}}] = Dispatch.handlers(c.env.id, "crash.report")
    assert dpl == d1.id

    # the bundle is served to workerd from storage through the bridge (the build's copy was dropped)
    assert {:ok, %{"result" => "v1:id-42007"}} = invoke(c.env, v1)

    v2 =
      create(
        c,
        files(%{"lib/label.ts" => ~s|export const label = (s: string): string => "v2:" + s;\n|})
      )

    assert v2.status == :ready
    assert v2.deps == v1.deps

    {:ok, _} =
      Ops.run("scripts.deploy", c.admin, %{
        env_id: c.env.id,
        script_id: "app-hooks",
        version_id: v2.id
      })

    assert {:ok, %{"result" => "v2:id-42007"}} = invoke(c.env, v2)

    # correctness only; the 2 s budget is measured by bench/scripts_deploy_rollback.exs, never here
    {:ok, %{deployment: back}} =
      Ops.run("scripts.rollback", c.admin, %{env_id: c.env.id, script_id: "app-hooks"})

    assert back.version_id == v1.id
    k1 = Version.version_key(v1, c.env.id)
    assert [%{stable: %{version_key: ^k1}}] = Dispatch.handlers(c.env.id, "crash.report")
    assert {:ok, %{"result" => "v1:id-42007"}} = invoke(c.env, v1)

    # same sources again: the pinned imports are reused without any request and the bundle is byte-identical
    n = FakeEsm.requests()
    v3 = create(c, files())
    assert FakeEsm.requests() == n
    assert {v3.status, v3.deps, v3.bundle_sha256} == {:ready, v1.deps, v1.bundle_sha256}

    assert {:ok, %{files: [%{path: "lib/label.ts", status: "changed"}]}} =
             Ops.run("script_versions.diff", c.admin, %{
               project_id: c.prj.id,
               from: v1.id,
               to: v2.id
             })
  end

  test "an import of a server file outside the upload fails the build", c do
    secret = Path.join(System.tmp_dir!(), "ket-secret-#{System.unique_integer([:positive])}.txt")
    File.write!(secret, "server secret")
    on_exit(fn -> File.rm(secret) end)

    v = create(c, %{"index.ts" => "import s from #{inspect(secret)};
export const x = s;
"})
    assert v.status == :failed

    assert Enum.any?(
             v.diagnostics,
             &(&1["severity"] == "error" and &1["message"] =~ "outside the uploaded sources")
           )
  end

  test "esbuild errors fail the build with locations", c do
    v = create(c, %{"index.ts" => "import \"./missing\";\ncrash.report = () => 1;\n"})
    assert v.status == :failed

    assert [
             %{"source" => "esbuild", "severity" => "error", "file" => "index.ts", "line" => 1}
             | _
           ] = v.diagnostics
  end

  test "a module that throws or loops at load fails at manifest extraction; production is untouched",
       c do
    v = create(c, %{"index.ts" => "throw new Error(\"boom at load\");\n"})
    assert v.status == :failed

    assert [%{"source" => "manifest", "message" => msg}] =
             Enum.filter(v.diagnostics, &(&1["severity"] == "error"))

    assert msg =~ "boom at load"

    loop = create(c, %{"index.ts" => "for (;;) {}\n"})
    assert loop.status == :failed

    assert Enum.any?(
             loop.diagnostics,
             &(&1["source"] == "manifest" and &1["message"] =~ ~r/killed|exceeded|unreachable/)
           )

    assert Runtime.check() == :ok
  end

  test "an invalid manifest and an unknown npm package fail with diagnostics", c do
    v = create(c, %{"index.ts" => "crash.report = hook({ durable: true }, () => {});\n"})
    assert v.status == :failed
    assert Enum.any?(v.diagnostics, &(&1["message"] =~ "durable is only for .background"))

    v = create(c, %{"index.ts" => "import x from \"no-such-pkg\";\ncrash.report = () => x;\n"})
    assert v.status == :failed
    assert [%{"source" => "deps", "package" => "no-such-pkg"}] = v.diagnostics
  end

  test "type errors are advisory warnings attached after ready", c do
    if System.find_executable(Application.get_env(:ket, :boot)[:tsc_bin] || "tsc") do
      id =
        c
        |> create(
          files(%{"lib/label.ts" => ~s|export const label = (s: string): number => "v1:" + s;\n|})
        )
        |> Map.fetch!(:id)

      {:ok, v} = Store.get_version(c.prj.id, id)
      assert v.status == :ready

      assert Enum.any?(
               v.diagnostics,
               &(&1["source"] == "tsc" and &1["severity"] == "warning" and
                   &1["file"] == "lib/label.ts")
             )
    end
  end
end
