defmodule Ket.Ops.ScriptDevOpsTest do
  # The CLI's Ops (03 §15): script_types.generate (`ket types`), script_runtime.get and scripts.dev_bridge
  # (`ket dev --remote`). The bridge tables are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Events, Ops, Tenancy}
  alias Ket.Scripts.Bridge
  alias Ket.Tenancy.{Member, Membership}

  defmodule Echo do
    @moduledoc false
    def call(call, args), do: {:ok, %{args: args, env_id: call.env_id}}
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{
      prj: prj,
      dev: env.("dev", :development),
      prod: env.("prod", :production),
      admin: member.("a@b.c", "admin"),
      viewer: member.("v@b.c", "viewer")
    }
  end

  describe "script_types.generate" do
    test "renders the project's names as a Ket.Register augmentation", c do
      {:ok, _} =
        Tenancy.create_client(%{project_id: c.prj.id, slug: "server", platform: "server"})

      {:ok, _} = Tenancy.create_client(%{project_id: c.prj.id, slug: "web", platform: "web"})
      t = DateTime.utc_now()
      seen = %{first_seen: t, last_seen: t, volume_30d: 3}
      Events.record_discovered(c.prj.id, %{"signup" => seen, ~s(we"ird) => seen}, %{})

      assert {:ok, %{api_version: "2026-11", env_d_ts: dts, counts: counts}} =
               Ops.run("script_types.generate", c.viewer, %{
                 project_id: c.prj.id,
                 env_id: c.dev.id
               })

      assert counts["clients"] == 2
      assert dts =~ "declare global { namespace Ket { interface Register {"
      assert dts =~ ~s(  clients: "server" | "web";\n)
      assert dts =~ ~s("signup": Ket.JsonObject)
      # names are JSON string literals, so quotes cannot break out of the type
      assert dts =~ ~s("we\\"ird": Ket.JsonObject)
      assert String.ends_with?(dts, "} } }\nexport {};\n")
    end

    test "config vars are typed by their type, nullable without a default or a value in the env",
         c do
      prj = %{org_id: c.prj.org_id, project_id: c.prj.id}
      {:ok, _} = Ket.ConfigVars.create(prj, %{key: "limit", type: "number", default: 5}, "t")
      {:ok, _} = Ket.ConfigVars.create(prj, %{key: "banner", type: "string"}, "t")
      {:ok, _} = Ket.ConfigVars.create(prj, %{key: "rules", type: "json"}, "t")

      {:ok, _} =
        Ket.ConfigVars.create(
          prj,
          %{key: "on", type: "boolean", values: %{c.dev.id => true}},
          "t"
        )

      assert {:ok, %{env_d_ts: dts, counts: %{"config" => 4}}} =
               Ops.run("script_types.generate", c.viewer, %{project_id: c.prj.id})

      assert dts =~
               ~s(  config: { "banner": string | null; "limit": number; "on": boolean | null; "rules": Ket.JsonValue | null };
)

      assert {:ok, %{env_d_ts: dts}} =
               Ops.run("script_types.generate", c.viewer, %{
                 project_id: c.prj.id,
                 env_id: c.dev.id
               })

      assert dts =~ ~s("on": boolean;)
    end

    test "a new project types only its built-in registries; another project's env is not found",
         c do
      assert {:ok, %{env_d_ts: dts, counts: counts}} =
               Ops.run("script_types.generate", c.viewer, %{project_id: c.prj.id})

      assert Map.keys(counts) |> Enum.sort() == ~w(deviceTypes feedbackSources platforms)
      assert dts =~ ~s("server")
      refute dts =~ "events:"

      {:ok, other} = Tenancy.create_project(%{org_id: c.prj.org_id, slug: "b", name: "B"})

      assert {:error, %{code: :not_found}} =
               Ops.run("script_types.generate", c.viewer, %{
                 project_id: other.id,
                 env_id: c.dev.id
               })
    end
  end

  test "the CLI's routes (packages/cli/src/routes.json) are the registry's Op routes" do
    routes =
      Path.expand("../../../../packages/cli/src/routes.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.delete("//")

    for {name, [method, path]} <- routes do
      assert {:ok, op} = Ops.fetch(name), "#{name} is not an Op"
      assert op.http == {method |> String.downcase() |> String.to_existing_atom(), path}, name
    end
  end

  test "script_runtime.get reports the workerd and API versions", c do
    assert {:ok, %{workerd_version: v, compat_date: "2026-11-01", api_versions: ["2026-11" | _]}} =
             Ops.run("script_runtime.get", c.viewer, %{project_id: c.prj.id})

    assert v =~ ~r/^1\.\d{8}\.\d+$/
  end

  describe "scripts.dev_bridge" do
    setup do
      start_supervised!(Ket.Scripts.Runtime.Watchdog)
      dir = Path.join(System.tmp_dir!(), "ket-dev-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)
      start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})

      Application.put_env(:ket, :bridge_ops, %{
        "test.echo" => {nil, {Echo, :call}},
        "test.users" => {"users:read", {Echo, :call}}
      })

      on_exit(fn -> Application.delete_env(:ket, :bridge_ops) end)
      :ok
    end

    defp bridge(c, env, op, args, extra \\ %{}),
      do:
        Ops.run(
          "scripts.dev_bridge",
          c.admin,
          Map.merge(%{env_id: env.id, op: op, args: args}, extra)
        )

    test "runs an op in the environment, under the local manifest's capabilities", c do
      assert {:ok, %{ok: true, data: %{args: %{"a" => 1}, env_id: env_id}, read_only: false}} =
               bridge(c, c.dev, "test.echo", %{"a" => 1})

      assert env_id == c.dev.id

      assert {:ok, %{ok: false, error: %{code: :forbidden_capability}}} =
               bridge(c, c.dev, "test.users", %{})

      assert {:ok, %{ok: true}} =
               bridge(c, c.dev, "test.users", %{}, %{capabilities: %{users: "read"}})

      # the synthetic invocation is gone afterwards
      assert :ets.tab2list(:ket_inflight) == []
    end

    test "production is read-only: writes come back as would-do", c do
      assert {:ok, %{ok: true, read_only: true, would_do: [%{op: "events.trigger", name: "x"}]}} =
               bridge(c, c.prod, "events.trigger", %{"name" => "x", "props" => %{}}, %{
                 capabilities: %{events: ["x"]}
               })

      # the manifest's fine-grained grants apply too: another event name is refused
      assert {:ok, %{ok: false, error: %{code: :forbidden_capability}, would_do: []}} =
               bridge(c, c.prod, "events.trigger", %{"name" => "y", "props" => %{}}, %{
                 capabilities: %{events: ["x"]}
               })
    end

    test "the hook's allowlist applies; secrets.get, batch and unknown hooks are refused", c do
      assert {:ok, %{ok: false, error: %{code: :forbidden_capability}}} =
               bridge(c, c.dev, "test.echo", %{}, %{hook: "crash.report"})

      assert {:error, %{code: :forbidden}} = bridge(c, c.dev, "secrets.get", %{"name" => "x"})
      assert {:error, %{code: :forbidden}} = bridge(c, c.dev, "batch", %{})

      assert {:error, %{code: :invalid_input}} =
               bridge(c, c.dev, "test.echo", %{}, %{hook: "nope.x"})

      assert {:error, %{code: :forbidden}} =
               Ops.run("scripts.dev_bridge", c.viewer, %{env_id: c.dev.id, op: "test.echo"})
    end
  end
end
