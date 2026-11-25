defmodule Ket.Scripts.ElixirDeployTest do
  # Elixir hook versions through the JS pipeline (03 §13, review b-b60 H1/H2/M4): script_versions.create on an
  # `elixir` script, scripts.deploy, the registry handler and a real dispatch that loads the archive on first use
  # with a JSON-shaped ctx. The loader, code server and registry are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Scripts.{Dispatch, ElixirHooks, Hook, Store, Version}
  alias Ket.Scripts.ElixirHooks.Loader
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir

  @hooks """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"crash.report", priority: 5},
        {"http.route:GET /eh",
         auth: :pk,
         cors: %{origins: ["https://a.example"], max_age: 60},
         rate_limit: %{per_second: 5, by: :user}}
      ]

    @impl true
    def handle("crash.report", ctx, api) do
      {:ok, nil,
       [
         %{
           "t" => "crash.add_tags",
           "v" => [ctx["user"]["id"], to_string(Map.has_key?(ctx, "config")), api.invocation_id]
         }
       ]}
    end

    def handle(_, _, _), do: {:ok, nil, []}

    @impl true
    def capabilities, do: ["kv:write"]
  end
  """

  setup %{tmp_dir: dir} do
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

    on_exit(fn ->
      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      for e <- Loader.entries(), e.kind == :version, do: Loader.unload(e.key)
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

    m = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "admin"})
    admin = %Actor{kind: :member, id: m.id, org_id: org.id}

    {:ok, s} =
      Store.create_script(%{
        project_id: prj.id,
        slug: "eh",
        name: "EH",
        runtime: :elixir,
        origin: :dashboard,
        created_by: admin.id
      })

    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
    %{prj: prj, env: env, admin: admin, script: s}
  end

  test "a model never uploads an elixir version without a human approval (it compiles at upload)",
       c do
    model = %{c.admin | via: :mcp}

    assert {:error, %Ket.Error{code: :confirmation_required}} =
             Ops.run("script_versions.create", model, %{
               project_id: c.prj.id,
               script_id: "eh",
               files: %{"hooks.ex" => @hooks}
             })

    assert [] = Repo.all(Version)

    # a card the member approved for this call applies (review fu_helpers M2)
    approved = %{id: "prp_test", op: "script_versions.create"}

    assert {:ok, %{id: _}} =
             Ops.run(
               "script_versions.create",
               model,
               %{project_id: c.prj.id, script_id: "eh", files: %{"hooks.ex" => @hooks}},
               proposal: approved
             )
  end

  test "an elixir version builds, deploys and dispatches like a JS one", c do
    assert {:ok, %{id: id}} =
             Ops.run("script_versions.create", c.admin, %{
               project_id: c.prj.id,
               script_id: "eh",
               files: %{"hooks.ex" => @hooks}
             })

    v = Repo.get!(Version, id)
    assert v.status == :ready
    assert v.elixir_module == Atom.to_string(ElixirHooks.Build.namespace(v.id))
    assert v.manifest["capabilities"] == %{"kv" => "write"}
    assert v.manifest["runtime"] == "elixir"

    assert [%{hook_id: "crash.report", priority: 5}, %{hook_id: "http.route:GET /eh"}] =
             Repo.all(from(h in Hook, where: h.script_version_id == ^v.id, order_by: h.hook_id))

    refute ElixirHooks.loaded?(v.id)

    assert {:ok, %{deployment: _}} =
             Ops.run("scripts.deploy", c.admin, %{
               env_id: c.env.id,
               script_id: "eh",
               version_id: v.id
             })

    assert [%{priority: 5, stable: t}] =
             Dispatch.handlers(c.env.id, "crash.report")

    assert %{
             runtime: :elixir,
             version_key: key,
             capabilities: ["kv:write"],
             archive: %{sha256: _}
           } =
             t

    assert key == v.id

    # the option shapes the edge reads (M4)
    assert [route] = Dispatch.handlers(c.env.id, "http.route:GET /eh")
    assert route.auth == :pk
    assert %{origins: ["https://a.example"], max_age: 60} = route.cors
    assert route.rate_limit == %{rate: 5, burst: 5, by: :user}

    # an atom-keyed ctx, as the call sites build it, reaches the handler JSON-shaped with config (H2)
    assert {:ok, %{effects: [%{"t" => "crash.add_tags", "v" => ["usr_1", "true", "inv_" <> _]}]}} =
             Dispatch.run(c.env.id, "crash.report", fn -> %{user: %{id: "usr_1"}} end,
               trigger_id: "crs_1",
               inline: true
             )

    # loaded on its first dispatch on this node
    assert ElixirHooks.loaded?(v.id)
  end

  test "an elixir script needs .ex files or a plugin", c do
    assert {:error, %{code: :invalid_input, message: m}} =
             Ops.run("script_versions.create", c.admin, %{project_id: c.prj.id, script_id: "eh"})

    assert m =~ ".ex files"

    assert {:ok, %{id: id}} =
             Ops.run("script_versions.create", c.admin, %{
               project_id: c.prj.id,
               script_id: "eh",
               files: %{"hooks.ex" => "defmodule Hooks do\n  def x(, do: 1\nend\n"}
             })

    assert %{status: :failed, diagnostics: [_ | _]} = Repo.get!(Version, id)
  end
end
