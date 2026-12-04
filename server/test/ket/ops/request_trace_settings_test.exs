defmodule Ket.Ops.RequestTraceSettingsTest do
  # 13 §16, §18: the request_trace_settings.* Ops through the registry (permissions, audit, positions, test)
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    member = fn role ->
      m = Repo.insert!(%Member{email: "#{role}@b.c"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    end

    %{org: org, env: prod, owner: member.("owner"), plain: member.("member")}
  end

  test "env settings: defaults, update audited, a bad expression refused with its position", c do
    assert {:ok, %{scope: "env", settings: %{percent: 5.0, enabled: true}, overrides: []}} =
             Ops.run("request_trace_settings.get", c.owner, %{"env_id" => c.env.id})

    assert {:ok,
            %{settings: %{percent: 25.0, expression: "request.type == \"ai\""}, overrides: o}} =
             Ops.run("request_trace_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "percent" => 25,
               "expression" => "request.type == \"ai\""
             })

    assert Enum.sort(o) == ["expression", "percent"]

    assert [
             %Entry{
               op: "request_trace_settings.update",
               changes: %{"request_traces" => %{"percent" => [nil, _]}}
             }
           ] =
             Repo.all(Entry)

    assert {:error,
            %Ket.Error{
              code: :invalid_input,
              details: %{errors: [%{path: "expression", line: 1, col: col}]}
            }} =
             Ops.run("request_trace_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "expression" => "request.nope > 1"
             })

    assert is_integer(col)

    assert {:ok, %{settings: %{percent: 5.0}}} =
             Ops.run("request_trace_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "percent" => nil
             })
  end

  test "instance settings need instance admin", c do
    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("request_trace_settings.get_instance", c.plain, %{"org_id" => c.org.id})

    assert {:ok, %{scope: "instance", settings: %{percent: 0.0}}} =
             Ops.run("request_trace_settings.get_instance", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{settings: %{percent: 1.0}}} =
             Ops.run("request_trace_settings.update_instance", c.owner, %{
               "org_id" => c.org.id,
               "percent" => 1
             })
  end

  test "variables and test", c do
    assert {:ok, %{variables: vars}} =
             Ops.run("request_trace_settings.variables", c.owner, %{"env_id" => c.env.id})

    assert length(vars) >= 13
    assert Enum.any?(vars, &(&1.name == "response.duration_ms"))

    assert {:ok, %{matches: 1, results: [%{match: true}, %{match: false}]}} =
             Ops.run("request_trace_settings.test", c.owner, %{
               "env_id" => c.env.id,
               "expression" => "request.type == \"ai\" && response.duration_ms > 3000",
               "samples" => [
                 %{"request.type" => "ai", "response.duration_ms" => 4100},
                 %{"request.type" => "flags", "response.duration_ms" => 4100}
               ]
             })

    assert {:ok, %{error: %{line: 1}, results: []}} =
             Ops.run("request_trace_settings.test", c.owner, %{
               "env_id" => c.env.id,
               "expression" => "1 +",
               "samples" => [%{}]
             })
  end
end
