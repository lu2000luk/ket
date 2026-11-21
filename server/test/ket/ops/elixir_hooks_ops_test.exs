defmodule Ket.Ops.ElixirHooksOpsTest do
  # The elixir_hooks.* and plugins.* Ops (03 §13): operator-only (ADR-46, OD-08: instance:admin, org owner/admin),
  # audited, scoped to the project. The loader is node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Scripts.ElixirHooks
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir

  @source """
  defmodule Hooks do
    use Ket.Hooks
    def hooks, do: [{"crash.report", []}]
    def handle("crash.report", ctx, _api), do: {:ok, nil, [%{"t" => "crash.set_priority", "v" => ctx["n"]}]}
  end
  """

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: dir)

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      for e <- ElixirHooks.loaded(), e.kind == :version, do: ElixirHooks.Loader.unload(e.key)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    admin = member.("a@b.c", "admin")
    owner = member.("o@b.c", "owner")
    plain = member.("p@b.c", "member")
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: plain.id, role: "project_admin"})

    %{org: org, prj: prj.id, env: env.id, admin: admin, owner: owner, project_admin: plain}
  end

  test "create, list, get, load, test, unload, delete", c do
    assert {:ok, v} =
             Ops.run("elixir_hooks.create", c.owner, %{
               "project_id" => c.prj,
               "slug" => "sync",
               "files" => %{"hooks.ex" => @source},
               "message" => "v1"
             })

    assert %{status: "ready", loaded: false, loaded_here: false, number: 1, message: "v1"} = v

    assert {:ok, %{versions: [%{id: id}], next: nil}} =
             Ops.run("elixir_hooks.list", c.admin, %{"project_id" => c.prj})

    assert id == v.id

    assert {:ok, %{versions: []}} =
             Ops.run("elixir_hooks.list", c.admin, %{"project_id" => c.prj, "slug" => "other"})

    assert {:ok, %{id: ^id}} =
             Ops.run("elixir_hooks.get", c.admin, %{"project_id" => c.prj, "id" => id})

    assert {:ok, %{loaded: true, loaded_here: true}} =
             Ops.run("elixir_hooks.load", c.admin, %{"project_id" => c.prj, "id" => id})

    assert {:ok, %{status: "ok", effects: [%{"v" => 7}]}} =
             Ops.run("elixir_hooks.test", c.admin, %{
               "env_id" => c.env,
               "id" => id,
               "hook" => "crash.report",
               "ctx" => %{"n" => 7}
             })

    assert {:error, %{code: :conflict}} =
             Ops.run("elixir_hooks.delete", c.admin, %{"project_id" => c.prj, "id" => id})

    assert {:ok, %{loaded: false, loaded_here: false}} =
             Ops.run("elixir_hooks.unload", c.admin, %{"project_id" => c.prj, "id" => id})

    assert {:ok, _} =
             Ops.run("elixir_hooks.delete", c.admin, %{"project_id" => c.prj, "id" => id})

    ops = Repo.all(from(e in Entry, where: e.org_id == ^c.org.id, select: e.op))

    for op <-
          ~w(elixir_hooks.create elixir_hooks.load elixir_hooks.test elixir_hooks.unload elixir_hooks.delete),
        do: assert(op in ops, op)
  end

  test "operator-only: project admins, API keys and scripts are refused", c do
    params = %{"project_id" => c.prj, "slug" => "sync", "files" => %{"hooks.ex" => @source}}

    key = %Actor{kind: :api_key, key_kind: :sk, id: "key_x", org_id: c.org.id}

    script = %Actor{
      kind: :script,
      id: "scv_x",
      org_id: c.org.id,
      scopes: ["instance:admin", "scripts:admin"],
      env_ids: [c.env]
    }

    for actor <- [c.project_admin, key, script] do
      assert {:error, %{code: :forbidden}} = Ops.run("elixir_hooks.create", actor, params)

      assert {:error, %{code: :forbidden}} =
               Ops.run("plugins.reload", actor, %{"org_id" => c.org.id})
    end

    assert Repo.aggregate(ElixirHooks.Version, :count) == 0
  end

  test "plugins.list and plugins.reload", c do
    assert {:ok, %{enabled: true, plugins: []}} =
             Ops.run("plugins.list", c.owner, %{"org_id" => c.org.id})

    ElixirHooks.put_plugins_dir(nil)

    assert {:error, %{code: :unavailable}} =
             Ops.run("plugins.reload", c.owner, %{"org_id" => c.org.id})

    dir = Path.join(c.tmp_dir, "plugins")
    File.mkdir_p!(dir)
    ElixirHooks.put_plugins_dir(dir)
    on_exit(fn -> ElixirHooks.put_plugins_dir(nil) end)

    assert {:ok, %{dir: ^dir, plugins: []}} =
             Ops.run("plugins.reload", c.owner, %{"org_id" => c.org.id})
  end
end
