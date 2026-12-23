# Runs inside the drill's Ket node (bin/ket rpc). DRILL_STEP:
#   fixture  the data that is backed up: an org with two environments, flags with rules and rollouts, DRILL_EVENTS
#            events, a config variable and a deployed script; ends when every event is in the analytics database
#   deploy   after a restore: the restored instance still builds and deploys a script
# Prints `drill: <step> ok`, or raises.
import Ecto.Query
alias Ket.{Actor, Ops, Repo, Tenancy}
alias Ket.Analytics.Migrate
alias Ket.Tenancy.{Member, Membership}

wait = fn wait, what, tries, fun ->
  cond do
    v = fun.() -> v
    tries == 0 -> raise "drill: timed out waiting for #{what}"
    true -> Process.sleep(500) && wait.(wait, what, tries - 1, fun)
  end
end

op = fn actor, name, input ->
  case Ops.run(name, actor, input) do
    {:ok, r} -> r
    {:error, e} -> raise "drill: #{name}: #{e.message}"
  end
end

deploy = fn actor, project, env, text ->
  v =
    op.(actor, "script_versions.create", %{
      project_id: project.id,
      script_id: "drill",
      files: %{"index.ts" => text}
    })

  wait.(wait, "the script build", 240, fn ->
    case op.(actor, "script_versions.get", %{project_id: project.id, id: v.id}) do
      %{status: s} when s in ["ready", :ready] -> true
      %{status: s} = v when s in ["failed", :failed] -> raise "drill: build failed: #{inspect(v)}"
      _ -> false
    end
  end)

  %{ready: true} =
    op.(actor, "scripts.deploy", %{env_id: env.id, script_id: "drill", version_id: v.id})
end

step = System.get_env("DRILL_STEP", "fixture")

case step do
  "fixture" ->
    {:ok, org} = Tenancy.create_org(%{slug: "drill", name: "Drill"})
    {:ok, project} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    [env, _staging] =
      for {slug, kind} <- [{"dev", :development}, {"staging", :staging}] do
        {:ok, e} =
          Tenancy.create_environment(%{
            project_id: project.id,
            slug: slug,
            name: slug,
            kind: kind
          })

        e
      end

    m = Repo.insert!(%Member{email: "drill@example.com", name: "Drill"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    actor = %Actor{kind: :member, id: m.id, org_id: org.id}

    for {key, rules} <- [
          {"half", [%{expr: "true", rollout: 50_000, split: [["on", 100_000]]}]},
          {"italians", [%{expr: ~s(geo.country == "IT"), serve: "on"}]},
          {"grown-ups", [%{expr: "user.props.age >= 40", serve: "on"}]}
        ] do
      op.(actor, "flags.create", %{
        project_id: project.id,
        key: key,
        name: key,
        value_type: "boolean"
      })

      op.(actor, "flags.update", %{env_id: env.id, key: key, rules: rules})
      op.(actor, "flags.set_state", %{env_id: env.id, key: key, enabled: true, comment: "drill"})
    end

    op.(actor, "config_vars.create", %{
      project_id: project.id,
      key: "maxDiscount",
      type: "number",
      default: 10,
      values: %{env.id => 25}
    })

    op.(actor, "scripts.create", %{project_id: project.id, slug: "drill", name: "Drill"})

    deploy.(actor, project, env, """
    capabilities({ kv: "write" });
    events.event("signup").trigger = async (ctx) => { await ctx.user.kv.set("welcomed", true); };
    """)

    total = "DRILL_EVENTS" |> System.get_env("20000") |> String.to_integer()
    from_ms = System.os_time(:millisecond) - 7 * 86_400_000

    accepted =
      1..total
      |> Stream.map(fn i ->
        %{
          "uuid" => Ecto.UUID.generate(),
          "event" => Enum.at(~w($pageview signup purchase), rem(i, 3)),
          "app_user_id" => "user_#{rem(i, 500)}",
          "ts" =>
            (from_ms + i * 1000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
          "properties" => %{
            "n" => i,
            "plan" => Enum.at(~w(free pro), rem(i, 2)),
            "price" => i / 4
          }
        }
      end)
      |> Stream.chunk_every(1000)
      |> Enum.reduce(0, fn chunk, n ->
        n +
          op.(actor, "events.capture", %{env_id: env.id, events: chunk, historical: true}).accepted
      end)

    side = Migrate.side(Ket.Analytics.name(), :read)

    wait.(wait, "#{accepted} events in the analytics database", 240, fn ->
      match?({:ok, n} when n >= accepted, Migrate.count(side, "events"))
    end)

  "deploy" ->
    m = Repo.one!(from m in Member, where: m.email == "drill@example.com")
    [org] = Tenancy.list_orgs()
    [project] = Tenancy.list_projects(org.id)
    env = Enum.find(Tenancy.list_environments(project.id), &(&1.slug == "dev"))
    actor = %Actor{kind: :member, id: m.id, org_id: org.id}

    deploy.(actor, project, env, """
    capabilities({ kv: "write" });
    events.event("signup").trigger = async (ctx) => { await ctx.user.kv.set("welcomed", "again"); };
    """)
end

IO.puts("drill: #{step} ok")
