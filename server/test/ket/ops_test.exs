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
      required: [:project_id],
      additionalProperties: false
    },
    derive?: false
  )
end

defmodule Ket.OpsTest.EnvInput do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(
    %{
      type: :object,
      properties: %{env_id: %OpenApiSpex.Schema{type: :string}},
      required: [:env_id],
      additionalProperties: false
    },
    derive?: false
  )
end

defmodule Ket.OpsTest.Open do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(%{type: :object, properties: %{a: %OpenApiSpex.Schema{type: :string}}},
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

  defmodule Boom do
    @moduledoc false
    use Ket.Op, [name: "test.boom", risk: :write] ++ Common.common()

    @impl true
    def run(_actor, _input, _opts), do: {:error, :boom}
  end

  defmodule Raises do
    @moduledoc false
    use Ket.Op, [name: "test.raises", risk: :write] ++ Common.common()

    @impl true
    def run(_actor, _input, _opts), do: raise("select * from secrets where v = 'hunter2'")
  end

  defmodule Nested do
    @moduledoc false
    use Ket.Op,
        [name: "test.nested", risk: :write, sensitive_inputs: [:secret]] ++ Common.common()

    @impl true
    def run(_actor, _input, _opts) do
      changes = %{
        "cfg" => %{"secret" => "s1", "list" => [%{secret: "s2"}], "ok" => "visible"},
        "pair" => [%{"secret" => "old"}, %{"secret" => "new"}]
      }

      {:ok, %{id: "n_1"}, changes}
    end
  end

  # one Op per risk x confirm, scoped to an environment (07 §4.7 matrix)
  for risk <- [:read, :write, :destructive, :egress, :irreversible],
      confirm <- [:never, :destructive, :production, :always] do
    opts =
      [name: "test.m", risk: risk, confirm: confirm] ++
        Keyword.merge(Common.common(),
          scope: :environment,
          input: Ket.OpsTest.EnvInput,
          output: Ket.OpsTest.EnvInput,
          http: {:post, "/api/v1/environments/:env_id/m"}
        )

    Module.create(
      Module.concat(__MODULE__, "M_#{risk}_#{confirm}"),
      quote do
        use Ket.Op, unquote(Macro.escape(opts))
        @impl true
        def run(_actor, _input, _opts), do: {:ok, %{}}
      end,
      Macro.Env.location(__ENV__)
    )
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

  defp create(c, params, actor \\ nil, opts \\ []),
    do:
      Ops.run(
        "environments.create",
        actor || c.actor,
        Map.merge(%{"project_id" => c.p.id, "name" => "Staging", "kind" => "staging"}, params),
        Keyword.merge([ip: "10.0.0.1", user_agent: "test"], opts)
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
        id = %{org: :org_id, project: :project_id, environment: :env_id}[op.scope]

        # the public `shares.view`/`shares.export` (08 §2.14): the token names the environment, the router fills
        # env_id in
        # `:instance` Ops (21 §8.3-§8.4) name no target
        public = op.name in ["shares.view", "shares.export"] or op.scope == :instance
        assert public or id in schema.required, "#{op.name}: input must require #{id}"
        assert schema.additionalProperties == false, "#{op.name}: additionalProperties: false"
        assert Enum.all?(op.sensitive_inputs, &Map.has_key?(schema.properties, &1)), op.name

        {_method, path} = op.http
        assert String.starts_with?(path, "/api/v1/"), op.name

        # the share-key endpoints (21 §9) take the environment in the body, so the path names none
        assert public or String.starts_with?(path, "/api/v1/peering/") or
                 String.contains?(path, ":#{id}"),
               "#{op.name}: path must carry :#{id}"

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

      assert_raise ArgumentError, ~r/additionalProperties/, fn ->
        Ket.Op.build!(M, Keyword.put(base, :input, Ket.OpsTest.Open))
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Ket.Op.build!(M, Keyword.delete(base, :risk))
      end
    end
  end

  describe "run/4" do
    test "creates the environment and its audit row", c do
      assert {:ok, %{slug: "staging", kind: :staging} = env} =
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
      # a project-scoped write is not env-specific: confirmed like production
      assert {:error, %Ket.Error{code: :confirmation_required}} =
               create(c, %{"slug" => "staging"}, mcp)

      assert length(audits()) == 1
    end

    test "redaction is recursive over maps, lists and diff pairs", c do
      assert {:ok, _} = Ops.run(T.Nested, c.actor, %{"project_id" => c.p.id})
      assert [%{changes: changes}] = audits()

      assert changes == %{
               "cfg" => %{
                 "secret" => "[redacted]",
                 "list" => [%{"secret" => "[redacted]"}],
                 "ok" => "visible"
               },
               "pair" => [%{"secret" => "[redacted]"}, %{"secret" => "[redacted]"}]
             }
    end

    test "agent and mcp actors cannot pass sensitive inputs", c do
      params = %{"project_id" => c.p.id, "secret" => "hunter2"}

      for kind <- [:agent, :mcp] do
        actor = %Actor{kind: kind, id: "key_x", org_id: c.org.id, on_behalf_of: c.mem.id}

        assert {:error, %Ket.Error{code: :input_required, details: %{fields: [:secret]}}} =
                 Ops.run(T.Secret, actor, params)
      end

      assert audits() == []
      assert {:ok, _} = Ops.run(T.Secret, c.actor, params)
    end

    test "unexpected results and exceptions become a generic internal error", c do
      params = %{"project_id" => c.p.id}

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Ket.Error{code: :internal, status: 500, message: "internal error"}} =
                 Ops.run(T.Boom, c.actor, params)
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, %Ket.Error{code: :internal, message: "internal error", details: d}} =
                   Ops.run(T.Raises, c.actor, params)

          assert d == %{}
        end)

      assert log =~ "test.raises"
      assert audits() == []
    end

    test "a failing audit insert is an internal error and rolls the Op back", c do
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Ket.Error{code: :internal}} =
                 create(c, %{"slug" => "x"}, nil, ip: 123)
      end)

      assert envs() == []
      assert audits() == []
    end

    test "unregistered ops by name are not_found", c do
      assert {:error, %Ket.Error{code: :not_found}} = Ops.run("test.boom", c.actor, %{})
    end

    test "an Op failing inside an outer transaction keeps the outer work", c do
      assert {:ok, :done} =
               Repo.transact(fn ->
                 {:ok, _} =
                   Tenancy.create_environment(%{
                     project_id: c.p.id,
                     slug: "outer",
                     name: "Outer",
                     kind: :custom
                   })

                 assert {:error, %Ket.Error{code: :conflict}} =
                          Ops.run(T.FailAfterWrite, c.actor, %{
                            "project_id" => c.p.id,
                            "slug" => "inner"
                          })

                 assert {:ok, _} = create(c, %{"slug" => "inner-ok"})
                 {:ok, :done}
               end)

      assert Enum.sort(Enum.map(envs(), & &1.slug)) == ["inner-ok", "outer"]
      assert length(audits()) == 1
    end

    # 07 §4.7 for :agent/:mcp: D, E, I always; W in production (project-scope Ops have no env: production);
    # `confirm: :always` always; `:production` only in production
    test "confirmation matrix", c do
      mk = fn slug, kind ->
        {:ok, env} =
          Tenancy.create_environment(%{project_id: c.p.id, slug: slug, name: slug, kind: kind})

        env
      end

      mcp = %Actor{kind: :mcp, id: "key_x", org_id: c.org.id, on_behalf_of: c.mem.id}

      envs = [{mk.("dev", :development), false}, {mk.("prod", :production), true}]

      for risk <- [:read, :write, :destructive, :egress, :irreversible],
          confirm <- [:never, :destructive, :production, :always],
          {env, production} <- envs do
        needed =
          confirm == :always or risk in [:destructive, :egress, :irreversible] or
            (production and (risk == :write or confirm == :production))

        mod = Module.concat(T, "M_#{risk}_#{confirm}")
        label = inspect({risk, confirm, env.kind})
        result = Ops.run(mod, mcp, %{"env_id" => env.id})

        if needed,
          do: assert({:error, %Ket.Error{code: :confirmation_required}} = result, label),
          else: assert({:ok, _} = result, label)

        assert {:ok, _} = Ops.run(mod, c.actor, %{"env_id" => env.id})
      end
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
