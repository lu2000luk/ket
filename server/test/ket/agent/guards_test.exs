defmodule Ket.Agent.GuardsTest do
  # 07 §5.9 preconditions of the agent's script authoring loop, and the evidence a run collects from its calls.
  use Ket.RepoCase, async: false

  alias Ket.Agent.{Guards, Tools}
  alias Ket.Ops.Catalog
  alias Ket.Scripts.{Build, Deployment, Store, Version}
  alias Ket.Tenancy

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    m = Repo.insert!(%Tenancy.Member{email: "g@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: m.id, role: "admin"})
    agent = %Ket.Actor{kind: :agent, id: nil, org_id: org.id, on_behalf_of: m.id}

    %{
      org: org,
      prj: prj,
      agent: agent,
      dev: env.("dev", :development),
      prod: env.("prod", :production)
    }
  end

  # a ready version of a new script, deployed (superseded) in dev
  defp deployed_in_dev(c) do
    n = System.unique_integer([:positive])

    {:ok, s} =
      Store.create_script(%{
        project_id: c.prj.id,
        slug: "s#{n}",
        name: "S",
        runtime: :js,
        origin: :dashboard,
        created_by: "mem_test"
      })

    v =
      Repo.insert!(%Version{
        script_id: s.id,
        project_id: c.prj.id,
        number: 1,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "bundle #{n}"),
        source_sha256: :crypto.hash(:sha256, "source #{n}"),
        manifest: %{},
        deps: %{},
        created_by: "mem_test"
      })

    Repo.insert!(%Deployment{
      env_id: c.dev.id,
      script_id: s.id,
      script_version_id: v.id,
      track: :stable,
      status: :superseded,
      created_by: "mem_test"
    })

    v.id
  end

  defp ctx(env, evidence), do: %{run: %{env_id: env.id}, evidence: MapSet.new(evidence)}
  defp op(name), do: %{name: name}

  @files %{"index.ts" => "crash.report = () => 1;\n"}

  test "a version upload needs a clean type-check of the same files in this run", c do
    sha = Build.source_sha(@files, "index.ts")
    args = %{"script_id" => "s", "files" => @files}

    assert {:error, %{code: :precondition_failed, details: %{source_sha: ^sha}}} =
             Guards.check(ctx(c.dev, []), op("script_versions.create"), args)

    assert :ok =
             Guards.check(ctx(c.dev, ["typecheck:" <> sha]), op("script_versions.create"), args)

    # other files, or another entry, are another sha
    changed = Map.put(args, "files", %{"index.ts" => "crash.report = () => 2;\n"})

    assert {:error, _} =
             Guards.check(
               ctx(c.dev, ["typecheck:" <> sha]),
               op("script_versions.create"),
               changed
             )

    assert {:error, _} =
             Guards.check(
               ctx(c.dev, ["typecheck:" <> sha]),
               op("script_versions.create"),
               Map.put(args, "entry", "main.ts")
             )

    # the same pairs in another order are the same sources
    two = %{"a.ts" => "1", "index.ts" => "2"}

    assert Build.source_sha(two, nil) ==
             Build.source_sha(Map.new(Enum.reverse(Enum.to_list(two))), "index.ts")
  end

  test "a deploy needs a passing test of that version; production also a non-production deploy first",
       c do
    v = Ket.ID.generate("scv")
    args = %{"script_id" => "s", "version_id" => v}
    deployed = deployed_in_dev(c)

    assert {:error, %{code: :precondition_failed, message: msg}} =
             Guards.check(ctx(c.dev, []), op("scripts.deploy"), args)

    assert msg =~ "scripts_test_cases"
    assert :ok = Guards.check(ctx(c.dev, ["tested:" <> v]), op("scripts.deploy"), args)

    to_prod = Map.put(args, "env_id", c.prod.id)

    assert {:error, %{code: :precondition_failed, message: msg}} =
             Guards.check(ctx(c.dev, ["tested:" <> v]), op("scripts.deploy"), to_prod)

    assert msg =~ "non-production"

    deployed_args = %{to_prod | "version_id" => deployed}

    assert :ok =
             Guards.check(
               ctx(c.dev, ["tested:" <> deployed]),
               op("scripts.deploy"),
               deployed_args
             )

    # a run in production: the run's env is the default target
    assert {:error, _} = Guards.check(ctx(c.prod, ["tested:" <> v]), op("scripts.deploy"), args)

    assert :ok =
             Guards.check(ctx(c.prod, ["tested:" <> deployed]), op("scripts.deploy"), %{
               args
               | "version_id" => deployed
             })

    assert :ok = Guards.check(ctx(c.dev, []), op("scripts.list"), %{})
  end

  test "evidence: a clean type-check, a passing test without errors" do
    tc = op("scripts.typecheck")
    assert ["typecheck:abc"] = Guards.evidence(tc, %{}, %{ok: true, source_sha: "abc"})
    assert [] = Guards.evidence(tc, %{}, %{ok: false, source_sha: "abc"})

    skipped = [%{"severity" => "info", "message" => "type-check skipped: tsc is not installed"}]
    assert [] = Guards.evidence(tc, %{}, %{ok: true, source_sha: "abc", diagnostics: skipped})

    t = op("scripts.test_cases")
    pass = %{version_id: "scv_1", passed: 3, errored: 0, timed_out: 0}
    assert ["tested:scv_1"] = Guards.evidence(t, %{}, pass)
    assert [] = Guards.evidence(t, %{}, %{pass | errored: 1})
    assert [] = Guards.evidence(t, %{}, %{pass | timed_out: 1})
    assert [] = Guards.evidence(t, %{}, %{pass | passed: 0})
    assert [] = Guards.evidence(t, %{}, Map.put(pass, :skipped, 2))
  end

  test "a refused call reaches the model as precondition_failed and runs nothing", c do
    {:ok, _, op} = Catalog.fetch("script_versions.create")

    ctx = %{
      run: %{env_id: c.dev.id, mode: :auto},
      actor: nil,
      index: %{"script_versions_create" => op},
      production: false,
      results: %{},
      evidence: MapSet.new(),
      next_ref: 1
    }

    assert {:done, %{"ok" => false, "code" => "precondition_failed", "content" => content}} =
             Tools.execute(ctx, "script_versions_create", %{"script_id" => "s", "files" => @files})

    assert content =~ "scripts_typecheck"

    # a deploy (confirm: :production) in a production run stays a proposal once its guard passes
    {:ok, _, deploy} = Catalog.fetch("scripts.deploy")
    v = deployed_in_dev(c)

    # the proposal card (#111) needs the run's scope and a member behind the agent
    prod = %{
      ctx
      | run: %{id: nil, org_id: c.org.id, project_id: c.prj.id, env_id: c.prod.id, mode: :auto},
        actor: c.agent,
        production: true,
        index: %{"scripts_deploy" => deploy}
    }

    assert {:pending, %{"op" => "scripts.deploy"}} =
             Tools.execute(%{prod | evidence: MapSet.new(["tested:" <> v])}, "scripts_deploy", %{
               "script_id" => "s",
               "version_id" => v
             })
  end
end
