defmodule Ket.Scripts.FlagLintTest do
  # Static warnings for per-user overrides a script sets on flags whose env ignores them (05 §10.3 as-built).
  use Ket.RepoCase, async: false

  alias Ket.Flags.Store
  alias Ket.Scripts.FlagLint
  alias Ket.Tenancy

  test "literal keys of ctx.user.flags.set and flags.override; computed keys are not seen" do
    files = %{
      "index.ts" => """
      flags.flag("beta").evaluate = async (ctx) => {
        await ctx.user.flags.set("beta", "on", { ttlMs: 1000 });
        await ctx.user.flags.set('promo.v2', "b");
        await flags.override(ctx.user, `gamma`, "on");
        await ctx.user.flags.set(key, "on");
        await ctx.user.flags.set(`x-${n}`, "on");
        await ctx.user.flags.get("not-a-set");
      };
      """,
      "lib/more.ts" => "const { flags } = ctx.user; flags.set( \"beta\" , \"off\");",
      "data.json" => 5
    }

    assert Enum.sort(FlagLint.keys(files)) == ["beta", "gamma", "promo.v2"]
    assert FlagLint.keys(%{"a.ts" => "flags.get('x')"}) == []
  end

  test "diagnostics name the envs where the flag is missing or has allow_user_overrides off; deploys warn per env" do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    sys = %Ket.Actor{kind: :system, id: "system", org_id: org.id}
    {:ok, _} = Store.create(prj.id, %{key: "beta", name: "beta", value_type: "boolean"}, sys)
    {:ok, _} = Store.update(dev.id, "beta", %{allow_user_overrides: true}, sys)

    assert FlagLint.diagnostics(prj.id, []) == []

    assert [beta, nope] = FlagLint.diagnostics(prj.id, ["beta", "nope"])

    assert %{
             "source" => "flags",
             "severity" => "warning",
             "flag_key" => "beta",
             "environments" => ["prod"]
           } = beta

    assert beta["message"] =~ "allow_user_overrides off in prod"
    assert %{"flag_key" => "nope", "environments" => envs} = nope
    assert Enum.sort(envs) == ["dev", "prod"]

    version = %{manifest: %{"flag_overrides" => ["beta", "nope"]}}

    assert FlagLint.deploy_warnings(dev.id, version) == [
             "ctx.user.flags.set(\"nope\"): no flag nope in this environment"
           ]

    assert [w1, _] = FlagLint.deploy_warnings(prod.id, version)
    assert w1 =~ "allow_user_overrides is off for beta"
    assert FlagLint.deploy_warnings(prod.id, %{manifest: %{}}) == []
  end
end
