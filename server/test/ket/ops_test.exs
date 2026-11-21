defmodule Ket.OpsTest.Input do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(
    %{
      type: :object,
      properties: %{
        project_id: %OpenApiSpex.Schema{type: :string},
        slug: %OpenApiSpex.Schema{type: :string},
        secret: %OpenApiSpex.Schema{type: :string}
      },
      required: [:project_id]
    },
    derive?: false
  )
end

defmodule Ket.OpsTest.Common do
  @moduledoc false
  @common [
    summary: "test",
    description: "test op",
    permission: "projects:write",
    scope: :project,
    input: Ket.OpsTest.Input,
    output: Ket.OpsTest.Input,
    http: {:post, "/api/v1/projects/:project_id/test"},
    toolset: :test
  ]

  def common, do: @common
end

defmodule Ket.OpsTest.Ops do
  @moduledoc false
  # unregistered Ops, called by module
  alias Ket.{Error, Tenancy}
  alias Ket.OpsTest.Common

  defmodule FailAfterWrite do
    @moduledoc false
    use Ket.Op, [name: "test.fail_after_write", risk: :write] ++ Common.common()

    @impl true
    def run(_actor, input, _opts) do
      {:ok, _} =
        Tenancy.create_environment(%{
          project_id: input.project_id,
          slug: input.slug,
          name: "x",
          kind: :custom
        })

      {:error, Error.new(:conflict, "late failure")}
    end
  end

  defmodule Secret do
    @moduledoc false
    use Ket.Op,
        [name: "test.secret", risk: :write, sensitive_inputs: [:secret]] ++
          Common.common()

    @impl true
    def run(_actor, _input, _opts), do: {:ok, %{id: "sec_1"}}
  end

  defmodule Always do
    @moduledoc false
    use Ket.Op,
        [name: "test.always", risk: :write, confirm: :always] ++ Common.common()

    @impl true
    def run(_actor, _input, _opts), do: {:ok, %{}}
  end

  defmodule Read do
    @moduledoc false
    use Ket.Op, [name: "test.read", risk: :read] ++ Common.common()

    @impl true
    def run(_actor, input, _opts), do: {:ok, Tenancy.list_environments(input.project_id)}
  end
end

defmodule Ket.OpsTest do
  # shared sandbox on Postgres: the concurrency test calls Ops from other processes
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.OpsTest.Common
  alias Ket.OpsTest.Ops, as: T
  alias Ket.Tenancy.{Environment, Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org, p: p, mem: mem, actor: actor}
  end

  defp create(c, params, actor \\ nil),
    do:
      Ops.run(
        "environments.create",
        actor || c.actor,
        Map.merge(%{"project_id" => c.p.id, "name" => "Staging", "kind" => "staging"}, params),
        ip: "10.0.0.1",
        user_agent: "test"
      )

  defp audits, do: Repo.all(Entry)
  defp envs, do: Repo.all(Environment)

  describe "registry" do
    test "introspection" do
      assert {:ok, %Ket.Op{module: Ket.Ops.Environments.Create, permission: "projects:admin"}} =
               Ops.fetch("environments.create")

      assert :error = Ops.fetch("nope.nope")
      assert "environments.create" in Enum.map(Ops.all(), & &1.name)
    end

    test "every Ket.Op module of the app is registered" do
      {:ok, modules} = :application.get_key(:ket, :modules)

      declared =
        for m <- modules, Code.ensure_loaded!(m), function_exported?(m, :__op__, 0), do: m

      assert Enum.sort(declared) == Enum.sort(Enum.map(Ops.all(), & &1.module))
    end

    # seed of the `parity` CI job (01 §3.4) and `mix ket.ops.lint` (07 §2.1)
    test "every Op has the metadata REST, MCP and the agent need" do
      for op <- Ops.all() do
        assert :rest in op.exposure, op.name

        assert Ket.Authz.valid?(op.permission),
               "#{op.name}: unregistered permission #{op.permission}"

        assert op.summary != "" and op.description != "", op.name
        assert op.examples != [], "#{op.name}: needs an example"

        schema = op.input.schema()
        id = Map.fetch!(%{org: :org_id, project: :project_id, environment: :env_id}, op.scope)
        assert id in schema.required, "#{op.name}: input must require #{id}"
        assert Enum.all?(op.sensitive_inputs, &Map.has_key?(schema.properties, &1)), op.name

        {_method, path} = op.http
        assert String.starts_with?(path, "/api/v1/"), op.name
        assert String.contains?(path, ":#{id}"), "#{op.name}: path must carry :#{id}"
        assert match?(%OpenApiSpex.Schema{}, op.output.schema()), op.name

        for %{input: input} <- op.examples,
            do:
              assert({:ok, _} = OpenApiSpex.cast_value(input, schema), "#{op.name}: bad example")
      end
    end

    test "bad declarations fail at compile time" do
      base = Common.common() ++ [name: "x.y", risk: :write]

      assert_raise ArgumentError, ~r/exposure/, fn ->
        Ket.Op.build!(M, Keyword.put(base, :exposure, [:mcp]))
      end

      assert_raise ArgumentError, ~r/name/, fn ->
        Ket.Op.build!(M, Keyword.put(base, :name, "Bad"))
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Ket.Op.build!(M, Keyword.delete(base, :risk))
      end
    end
  end

  describe "run/4" do
    test "creates the environment and its audit row", c do
      assert {:ok, %Environment{slug: "staging", kind: :staging} = env} =
               create(c, %{"slug" => "staging"})

      assert [a] = audits()
      assert a.op == "environments.create"
      assert a.resource_type == "environments"
      assert a.resource_id == env.id
      assert {a.org_id, a.project_id, a.env_id} == {c.org.id, c.p.id, nil}
      assert {a.actor_kind, a.actor_id, a.request_id} == {"member", c.mem.id, "req-1"}
      assert {a.ip, a.user_agent} == {"10.0.0.1", "test"}

      assert a.changes == %{
               "project_id" => [nil, c.p.id],
               "slug" => [nil, "staging"],
               "name" => [nil, "Staging"],
               "kind" => [nil, "staging"]
             }
    end

    test "invalid input: errors with paths, nothing written", c do
      assert {:error, %Ket.Error{code: :invalid_input, status: 400, details: %{errors: errors}}} =
               create(c, %{"slug" => "Bad Slug", "kind" => "nope"})

      assert Enum.sort(Enum.map(errors, & &1.path)) == ["/kind", "/slug"]

      assert {:error, %Ket.Error{code: :invalid_input, details: %{errors: [%{path: "/extra"}]}}} =
               create(c, %{"slug" => "ok", "extra" => 1})

      assert audits() == []
    end

    test "unknown op and unknown project are not_found", c do
      assert {:error, %Ket.Error{code: :not_found}} = Ops.run("nope.nope", c.actor, %{})

      assert {:error, %Ket.Error{code: :not_found, status: 404}} =
               create(c, %{"slug" => "s", "project_id" => Ket.ID.generate("prj")})
    end

    test "denied: forbidden, no change, no audit row", c do
      Repo.update_all(ProjectGrant, set: [role: "developer"])

      assert {:error,
              %Ket.Error{code: :forbidden, status: 403, details: %{permission: "projects:admin"}}} =
               create(c, %{"slug" => "staging"})

      assert envs() == []
      assert audits() == []
    end

    test "context errors map to Ket.Error; the failed call leaves no audit row", c do
      assert {:ok, _} = create(c, %{"slug" => "staging"})

      assert {:error,
              %Ket.Error{code: :conflict, details: %{errors: %{slug: ["has already been taken"]}}}} =
               create(c, %{"slug" => "staging"})

      assert length(audits()) == 1
    end

    test "an Op failing after its write leaves neither the write nor an audit row", c do
      Repo.update_all(ProjectGrant, set: [role: "developer"])

      assert {:error, %Ket.Error{code: :conflict, message: "late failure"}} =
               Ops.run(T.FailAfterWrite, c.actor, %{"project_id" => c.p.id, "slug" => "x"})

      assert envs() == []
      assert audits() == []
    end

    test "sensitive inputs are redacted in the audit row", c do
      assert {:ok, _} =
               Ops.run(T.Secret, c.actor, %{"project_id" => c.p.id, "secret" => "hunter2"})

      assert [%{changes: %{"secret" => "[redacted]", "project_id" => [nil, _]}}] = audits()
      refute inspect(audits()) =~ "hunter2"
    end

    test "agent and mcp actors hit the confirmation gate; members do not", c do
      mcp = %Actor{kind: :mcp, id: "key_x", org_id: c.org.id, on_behalf_of: c.mem.id}
      params = %{"project_id" => c.p.id}

      assert {:error, %Ket.Error{code: :confirmation_required}} = Ops.run(T.Always, mcp, params)
      assert {:ok, _} = Ops.run(T.Always, c.actor, params)
      # a write Op with confirm: :never runs for mcp
      assert {:ok, _} = create(c, %{"slug" => "staging"}, mcp)
      assert length(audits()) == 2
    end

    test "read Ops are authorized but not audited", c do
      assert {:ok, []} = Ops.run(T.Read, c.actor, %{"project_id" => c.p.id})
      assert audits() == []

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run(T.Read, %{c.actor | scopes: ["flags:read"]}, %{"project_id" => c.p.id})
    end

    # authz reads then the Op writes: a DEFERRED SQLite transaction would get SQLITE_BUSY here
    test "20 concurrent write Ops all commit", c do
      results =
        1..20
        |> Enum.map(fn i -> Task.async(fn -> create(c, %{"slug" => "env-#{i}"}) end) end)
        |> Task.await_many(30_000)

      assert Enum.all?(results, &match?({:ok, _}, &1)),
             inspect(Enum.reject(results, &match?({:ok, _}, &1)))

      assert length(envs()) == 20
      assert length(audits()) == 20
    end
  end
end
