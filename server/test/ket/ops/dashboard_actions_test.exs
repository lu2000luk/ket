defmodule Ket.Ops.DashboardActionsTest do
  # Action tiles: the tile's action is validated on save, and dashboards.run_action runs the deployed script's
  # jobs.run:<job> handler with the form's values as the job args (defaults filled, required and types checked),
  # returns its result or error with the invocation id, is audited, and needs jobs:write. The hook registry is a
  # singleton: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"jobs.run:refund", []}]

    @impl true
    def handle("jobs.run:refund", ctx, _api) do
      send(:ket_dashboard_actions_test, {:job, ctx})
      args = ctx["job"]["args"]
      if args["order"] == "boom", do: raise("refund failed"), else: {:ok, %{"refunded" => args}, []}
    end
  end
  """

  @action %{
    "script" => "billing",
    "job" => "refund",
    "label" => "Refund",
    "params" => [
      %{"name" => "order", "type" => "text", "required" => true},
      %{"name" => "amount", "type" => "number", "default" => 10},
      %{"name" => "notify", "type" => "boolean", "default" => false},
      %{"name" => "reason", "type" => "select", "options" => ["dup", "fraud"]}
    ]
  }

  setup do
    Process.register(self(), :ket_dashboard_actions_test)
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "web", name: "Web"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    {:ok, v} =
      ElixirHooks.create(
        %{org_id: org.id, project_id: p.id},
        %{slug: "billing", files: %{"hooks.ex" => @hooks}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(p.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_dashact"}, script: "billing")
    :ok = Dispatch.install(env.id, %{version: 1, project_id: p.id, org_id: org.id, hooks: hooks})

    owner = %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}

    {:ok, d} =
      Ops.run("dashboards.create", owner, %{
        "project_id" => p.id,
        "name" => "Ops",
        "tiles" => [%{"id" => "refund", "type" => "action", "action" => @action}]
      })

    %{org: org, p: p, env: env, owner: owner, d: d}
  end

  defp run_action(c, actor \\ nil, params) do
    Ops.run("dashboards.run_action", actor || c.owner, %{
      "env_id" => c.env.id,
      "id" => c.d.id,
      "tile_id" => "refund",
      "params" => params
    })
  end

  test "the action is validated when the tile is saved", c do
    assert [%{"type" => "action", "w" => 3, "h" => 2, "action" => @action}] = c.d.tiles

    for {bad, msg} <- [
          {Map.delete(@action, "job"), "jobs.run:<job>"},
          {Map.put(@action, "script", "Not A Slug"), "script slug"},
          {Map.put(@action, "style", "loud"), "style"},
          {Map.put(@action, "params", [%{"name" => "x", "type" => "color"}]), "type is one of"},
          {Map.put(@action, "params", [%{"name" => "x", "type" => "select"}]), "options"},
          {Map.put(@action, "params", [%{"name" => "x", "type" => "number", "default" => "a"}]),
           "default"},
          {Map.put(@action, "params", [
             %{"name" => "x", "type" => "text"},
             %{"name" => "x", "type" => "text"}
           ]), "unique"}
        ] do
      assert {:error, %Error{code: :invalid_input, message: m}} =
               Ops.run("dashboards.add_tile", c.owner, %{
                 "project_id" => c.p.id,
                 "id" => c.d.id,
                 "tile" => %{"type" => "action", "action" => bad}
               })

      assert m =~ msg
    end
  end

  test "runs the job with the form's values and defaults, returns its result, audited", c do
    assert {:ok,
            %{
              status: "ok",
              script: "billing",
              job: "refund",
              args: args,
              result: %{"refunded" => args},
              error: nil,
              inv_id: "inv_" <> _ = inv
            }} = run_action(c, %{"order" => "o1", "amount" => "12.5", "reason" => "dup"})

    assert args == %{"order" => "o1", "amount" => 12.5, "notify" => false, "reason" => "dup"}
    assert_received {:job, %{"job" => %{"name" => "refund", "args" => ^args, "id" => trigger}}}
    assert trigger =~ "dashboard:#{c.d.id}:refund:"

    assert [%Entry{changes: changes}] =
             Repo.all(from(e in Entry, where: e.op == "dashboards.run_action"))

    assert changes["inv_id"] == [nil, inv] and changes["status"] == [nil, "ok"]
  end

  test "a failing job is status error; bad params and a missing handler are refused", c do
    assert {:ok, %{status: "error", error: "error", result: nil}} =
             run_action(c, %{"order" => "boom"})

    for {params, msg} <- [
          {%{}, "order is required"},
          {%{"order" => "o", "amount" => "x"}, "amount is a number"},
          {%{"order" => "o", "reason" => "other"}, "one of its options"},
          {%{"order" => "o", "nope" => 1}, "unknown params: nope"}
        ] do
      assert {:error, %Error{code: :invalid_input, message: m}} = run_action(c, params)
      assert m =~ msg
    end

    {:ok, _} =
      Ops.run("dashboards.add_tile", c.owner, %{
        "project_id" => c.p.id,
        "id" => c.d.id,
        "tile" => %{
          "id" => "gone",
          "type" => "action",
          "action" => %{"script" => "billing", "job" => "missing"}
        }
      })

    assert {:error, %Error{code: :not_found, message: m}} =
             Ops.run("dashboards.run_action", c.owner, %{
               "env_id" => c.env.id,
               "id" => c.d.id,
               "tile_id" => "gone"
             })

    assert m =~ "no live jobs.run:missing handler"
  end

  test "a viewer may not run actions", c do
    mem = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: "viewer"})
    viewer = %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "r2"}

    assert {:error, %Error{code: :forbidden}} = run_action(c, viewer, %{"order" => "o1"})
    refute_received {:job, _}
  end
end
