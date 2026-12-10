defmodule Ket.Krm.HooksTest do
  # #554 (26 §15.3): krm.statusChanged, krm.checkChanged and krm.configApplied fire from their call sites
  # (Ket.Krm.set_state/3, status_report/2, config_ack/2) after the change commits, sync and .background, into an
  # installed Elixir hook module. The hook registry is a singleton: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Krm, Ops, Tenancy}
  alias Ket.Krm.Hooks
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership}

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"krm.statusChanged", []},
        {"krm.checkChanged.background", []},
        {"krm.configApplied", []}
      ]

    @impl true
    def handle(id, ctx, _api) do
      send(:ket_krm_hooks_test, {id, ctx})
      {:ok, nil, []}
    end
  end
  """

  setup do
    Process.register(self(), :ket_krm_hooks_test)
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    actor = %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: p.id},
        %{slug: "krm-hooks", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(p.id, v.id)

    {:ok, hooks} =
      ElixirHooks.handlers(v.id, %{deployment_id: "dpl_krmhooks"}, script: "krm-hooks")

    :ok = Dispatch.install(env.id, %{version: 1, project_id: p.id, org_id: org.id, hooks: hooks})

    {:ok, m} =
      Ops.run("krm_monitors.create", actor, %{
        "env_id" => env.id,
        "name" => "web-1",
        "labels" => %{"role" => "web"}
      })

    %{m: Repo.get!(Krm.Monitor, m.id)}
  end

  test "krm.statusChanged fires after a state change, once", c do
    {:ok, m} = Krm.set_state(c.m, "online", nil)
    assert_receive {"krm.statusChanged", ctx}, 5_000

    assert %{"state" => "online", "previous" => "pending", "reason" => nil, "user" => nil} = ctx

    assert %{"name" => "web-1", "state" => "online", "labels" => %{"role" => "web"}} =
             ctx["monitor"]

    # no change, no hook
    {:ok, _} = Krm.set_state(m, "online", nil)
    refute_receive {"krm.statusChanged", _}, 200
  end

  test "krm.checkChanged.background fires for checks that turned up or down in a status report",
       c do
    report = fn checks ->
      {:ok, _} = Krm.status_report(%{monitor_id: c.m.id}, %{"inventory" => %{"checks" => checks}})
    end

    # a new check that is up does not fire; a new one that is down does
    report.([
      %{"name" => "api", "up" => true},
      %{"name" => "db", "state" => "down", "kind" => "tcp"}
    ])

    assert_receive {"krm.checkChanged.background", %{"check" => db}}, 5_000
    assert %{"name" => "db", "up" => false, "kind" => "tcp", "previous" => nil} = db
    refute_receive {"krm.checkChanged.background", _}, 200

    report.([%{"name" => "api", "up" => 0}, %{"name" => "db", "state" => "down"}])
    assert_receive {"krm.checkChanged.background", %{"check" => api}}, 5_000
    assert %{"name" => "api", "up" => false, "previous" => true} = api
    refute_receive {"krm.checkChanged.background", _}, 200
  end

  test "krm.configApplied fires on an ack and on a rejection", c do
    {:ok, _} =
      Krm.config_ack(%{monitor_id: c.m.id}, %{"version" => 1, "ok" => false, "error" => "bad key"})

    assert_receive {"krm.configApplied", %{"version" => 1, "ok" => false, "error" => "bad key"}},
                   5_000

    {:ok, _} = Krm.config_ack(%{monitor_id: c.m.id}, %{"version" => 1})

    assert_receive {"krm.configApplied",
                    %{"ok" => true, "error" => nil, "monitor" => %{"name" => "web-1"}}},
                   5_000
  end

  test "checks are normalized: up as a boolean, 0/1 or a state; anything else is dropped" do
    assert Hooks.checks(%{
             "checks" => [
               %{"name" => "a", "up" => 1},
               %{"name" => "b", "state" => "up", "message" => "ok"},
               %{"name" => "c"},
               %{"up" => true},
               "x"
             ]
           }) == [
             %{"name" => "a", "kind" => nil, "up" => true, "message" => nil},
             %{"name" => "b", "kind" => nil, "up" => true, "message" => "ok"}
           ]

    assert Hooks.checks(nil) == []
  end
end
