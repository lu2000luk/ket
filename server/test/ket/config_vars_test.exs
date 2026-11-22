defmodule Ket.ConfigVarsTest do
  # Ket.ConfigVars and the config_vars.* Ops (03 §11, §18), the snapshot scripts see (§4.1, §4.3) and config by
  # reference in the invoke body. The snapshot cache is node-wide: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, ConfigVars, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Scripts.Runtime
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    {:ok, other} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "Other"})

    env = fn project, slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: project.id, slug: slug, name: slug, kind: kind})

      e
    end

    %{
      org: org,
      p: p,
      prod: env.(p, "prod", :production),
      stg: env.(p, "stg", :staging),
      foreign: env.(other, "prod", :production)
    }
  end

  defp member(c, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp create(c, actor, attrs) do
    Ops.run("config_vars.create", actor, Map.merge(%{"project_id" => c.p.id}, attrs))
  end

  test "defaults overlaid by per-env values; list, get and resolve", c do
    dev = member(c, "developer")

    assert {:ok, v} =
             create(c, dev, %{
               "key" => "maxFreeUserDiscount",
               "type" => "number",
               "default" => 10,
               "values" => %{c.prod.id => 25}
             })

    assert v.type == "number" and v.default == 10
    assert [%{env_id: prod_id, value: 25}] = v.values
    assert prod_id == c.prod.id

    assert {:ok, _} = create(c, dev, %{"key" => "alerts", "type" => "string"})

    assert {:ok, _} =
             create(c, dev, %{
               "key" => "flags",
               "type" => "json",
               "default" => %{"a" => [1, true]}
             })

    assert %{v: v1, vars: vars, models: [], clients: []} = ConfigVars.snapshot(c.prod.id)
    assert vars == %{"maxFreeUserDiscount" => 25, "alerts" => nil, "flags" => %{"a" => [1, true]}}
    assert v1 == Tenancy.get_environment(c.prod.id).config_version
    assert ConfigVars.snapshot(c.stg.id).vars["maxFreeUserDiscount"] == 10
    # another project's environment sees none of them
    assert ConfigVars.snapshot(c.foreign.id).vars == %{}
    assert %{v: 0, vars: %{}} = ConfigVars.snapshot(Ket.ID.generate("env"))

    assert {:ok, %{config_vars: [a, f, m], next: nil}} =
             Ops.run("config_vars.list", dev, %{"project_id" => c.p.id})

    assert {a.key, f.key, m.key} == {"alerts", "flags", "maxFreeUserDiscount"}

    assert {:ok, %{config_vars: [_], next: next}} =
             Ops.run("config_vars.list", dev, %{"project_id" => c.p.id, "limit" => 1})

    assert {:ok, %{config_vars: [_, _]}} =
             Ops.run("config_vars.list", dev, %{"project_id" => c.p.id, "after" => next})

    assert {:ok, %{key: "maxFreeUserDiscount"}} =
             Ops.run("config_vars.get", dev, %{"project_id" => c.p.id, "key" => v.id})

    assert {:ok, %{vars: %{"maxFreeUserDiscount" => 25}, v: ^v1}} =
             Ops.run("config_vars.resolve", dev, %{"env_id" => c.prod.id})
  end

  test "values are validated against the type, the 16 KiB and 64 KiB limits and the key format",
       c do
    dev = member(c, "developer")

    for {type, bad} <- [{"number", "1"}, {"boolean", 1}, {"string", 2}, {"json", nil}] do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               create(c, dev, %{
                 "key" => "k_#{type}",
                 "type" => type,
                 "values" => %{c.prod.id => bad}
               }),
             type
    end

    assert {:error, %Ket.Error{code: :invalid_input}} =
             create(c, dev, %{"key" => "1bad", "type" => "string"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             create(c, dev, %{
               "key" => "big",
               "type" => "string",
               "default" => String.duplicate("x", 16_400)
             })

    # each value fits, the environment's whole config does not
    chunk = String.duplicate("y", 16_000)

    for i <- 1..4 do
      assert {:ok, _} =
               create(c, dev, %{
                 "key" => "chunk#{i}",
                 "type" => "string",
                 "values" => %{c.stg.id => chunk}
               })
    end

    assert {:error, %Ket.Error{code: :invalid_input, details: %{env_id: env_id}}} =
             create(c, dev, %{
               "key" => "chunk5",
               "type" => "string",
               "values" => %{c.stg.id => chunk}
             })

    assert env_id == c.stg.id
    # rolled back: no chunk5
    assert {:error, %Ket.Error{code: :not_found}} = ConfigVars.get(c.p.id, "chunk5")

    # duplicate keys are a validation error, a foreign environment is not found
    assert {:error, _} = create(c, dev, %{"key" => "chunk1", "type" => "string"})

    assert {:error, %Ket.Error{code: :not_found}} =
             create(c, dev, %{
               "key" => "x",
               "type" => "string",
               "values" => %{c.foreign.id => "v"}
             })
  end

  test "set_value / unset_value per environment bump config_version and drop the cached snapshot",
       c do
    dev = member(c, "developer")
    {:ok, _} = create(c, dev, %{"key" => "limit", "type" => "number", "default" => 1})
    before = ConfigVars.snapshot(c.prod.id)
    assert before.vars["limit"] == 1
    stg_v = Tenancy.get_environment(c.stg.id).config_version

    assert {:ok, %{values: [%{value: 3}]}} =
             Ops.run("config_vars.set_value", dev, %{
               "env_id" => c.prod.id,
               "key" => "limit",
               "value" => 3
             })

    after_set = ConfigVars.snapshot(c.prod.id)
    assert after_set.vars["limit"] == 3 and after_set.v > before.v
    # staging untouched
    assert Tenancy.get_environment(c.stg.id).config_version == stg_v
    assert ConfigVars.snapshot(c.stg.id).vars["limit"] == 1

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("config_vars.set_value", dev, %{
               "env_id" => c.prod.id,
               "key" => "limit",
               "value" => "x"
             })

    # another project's environment: no grant there (and the var is not that project's)
    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("config_vars.set_value", dev, %{
               "env_id" => c.foreign.id,
               "key" => "limit",
               "value" => 2
             })

    # audited with old and new value
    [entry] = Repo.all(from e in Entry, where: e.op == "config_vars.set_value")
    assert entry.changes["value"] == [nil, 3]

    assert {:ok, %{values: []}} =
             Ops.run("config_vars.unset_value", dev, %{"env_id" => c.prod.id, "key" => "limit"})

    assert ConfigVars.snapshot(c.prod.id).vars["limit"] == 1
    # the context refuses a foreign environment too
    assert {:error, %Ket.Error{code: :not_found}} =
             ConfigVars.set_value(c.p.id, "limit", c.foreign.id, 2, "t")
  end

  test "update: rename, retype only when every value fits, default and clear_default", c do
    dev = member(c, "developer")

    {:ok, _} =
      create(c, dev, %{
        "key" => "n",
        "type" => "json",
        "default" => 1,
        "values" => %{c.prod.id => "s"}
      })

    assert {:error, %Ket.Error{code: :invalid_input, details: %{env_ids: [bad]}}} =
             Ops.run("config_vars.update", dev, %{
               "project_id" => c.p.id,
               "key" => "n",
               "type" => "number"
             })

    assert bad == c.prod.id

    assert {:ok, _} =
             Ops.run("config_vars.set_value", dev, %{
               "env_id" => c.prod.id,
               "key" => "n",
               "value" => 4
             })

    assert {:ok, %{type: "number", key: "count", default: 1}} =
             Ops.run("config_vars.update", dev, %{
               "project_id" => c.p.id,
               "key" => "n",
               "type" => "number",
               "new_key" => "count"
             })

    assert ConfigVars.snapshot(c.prod.id).vars == %{"count" => 4}

    assert {:ok, %{default: nil}} =
             Ops.run("config_vars.update", dev, %{
               "project_id" => c.p.id,
               "key" => "count",
               "clear_default" => true
             })

    assert ConfigVars.snapshot(c.stg.id).vars == %{"count" => nil}

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("config_vars.update", dev, %{
               "project_id" => c.p.id,
               "key" => "count",
               "default" => "x"
             })
  end

  test "delete erases every value; the key can be created again", c do
    dev = member(c, "developer")

    {:ok, _} =
      create(c, dev, %{"key" => "k", "type" => "boolean", "values" => %{c.prod.id => true}})

    assert ConfigVars.snapshot(c.prod.id).vars == %{"k" => true}

    assert {:ok, %{key: "k"}} =
             Ops.run("config_vars.delete", dev, %{"project_id" => c.p.id, "key" => "k"})

    assert ConfigVars.snapshot(c.prod.id).vars == %{}
    assert Repo.aggregate(Ket.ConfigVars.Value, :count) == 0
    assert {:ok, %{values: []}} = create(c, dev, %{"key" => "k", "type" => "string"})
  end

  test "permissions: config:read to read, config:write to change", c do
    viewer = member(c, "viewer")
    dev = member(c, "developer")
    {:ok, _} = create(c, dev, %{"key" => "k", "type" => "string"})

    assert {:ok, _} = Ops.run("config_vars.list", viewer, %{"project_id" => c.p.id})
    assert {:ok, _} = Ops.run("config_vars.resolve", viewer, %{"env_id" => c.prod.id})

    assert {:error, %Ket.Error{code: :forbidden}} =
             create(c, viewer, %{"key" => "x", "type" => "string"})

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("config_vars.set_value", viewer, %{
               "env_id" => c.prod.id,
               "key" => "k",
               "value" => "v"
             })
  end

  test "config by reference: the full config once per process, env and v, then {v}" do
    if :ets.whereis(:ket_wd_cfg_sent) == :undefined,
      do: :ets.new(:ket_wd_cfg_sent, [:set, :public, :named_table])

    cfg = %{v: 7, vars: %{"a" => 1}, models: [], clients: []}
    body = %{v: 1, env: "env_a", ctx: %{}}
    id = {:default, 99}

    assert Runtime.with_config(body, id, "boot1", cfg).config == cfg
    assert Runtime.with_config(body, id, "boot1", cfg).config == %{v: 7}
    # another env, another process, a restarted process, a new version: full again
    assert Runtime.with_config(%{body | env: "env_b"}, id, "boot1", cfg).config == cfg
    assert Runtime.with_config(body, {:default, 98}, "boot1", cfg).config == cfg
    assert Runtime.with_config(body, id, "boot2", cfg).config == cfg
    assert Runtime.with_config(body, id, "boot2", %{cfg | v: 8}).config.vars == %{"a" => 1}
    assert Runtime.with_config(body, id, "boot2", %{cfg | v: 8}).config == %{v: 8}
    # no snapshot: the body is unchanged
    assert Runtime.with_config(body, id, "boot2", nil) == body
  end
end
