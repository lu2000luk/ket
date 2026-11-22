defmodule Ket.SecretsTest do
  # Ket.Secrets and the secrets.* / script_egress.* Ops (03 §11, §18, §5.5). The plaintext cache is node-wide.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Secrets, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Scripts.EgressPolicy
  alias Ket.Secrets.{Cache, Value}
  alias Ket.Tenancy.{Member, ProjectGrant}

  @value "https://discord.com/api/webhooks/1/tok3n-prod"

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

  defp create(c, admin, extra \\ %{}) do
    Ops.run(
      "secrets.create",
      admin,
      Map.merge(
        %{
          "project_id" => c.p.id,
          "name" => "HOOK",
          "values" => %{c.prod.id => @value, c.stg.id => "staging-value"}
        },
        extra
      )
    )
  end

  test "create stores per-env values encrypted; list shows versions and fingerprints, never values",
       c do
    admin = member(c, "project_admin")
    assert {:ok, s} = create(c, admin)
    assert s.name == "HOOK"
    assert Enum.sort(Enum.map(s.values, & &1.env_id)) == Enum.sort([c.prod.id, c.stg.id])

    assert Enum.all?(
             s.values,
             &(&1.version == 1 and &1.kid == "test" and byte_size(&1.fingerprint) == 8)
           )

    # at rest: ciphertext only
    rows = Repo.all(Value)
    assert length(rows) == 2
    refute Enum.any?(rows, &(&1.ciphertext =~ "tok3n"))
    refute inspect(rows) =~ "tok3n"

    assert {:ok, %{secrets: [listed], next: nil}} =
             Ops.run("secrets.list", admin, %{"project_id" => c.p.id})

    assert listed.id == s.id
    refute inspect(listed) =~ "tok3n"

    # values are per environment
    assert Secrets.value(c.p.id, c.prod.id, "HOOK") == {:ok, @value}
    assert Secrets.value(c.p.id, c.stg.id, "HOOK") == {:ok, "staging-value"}
    assert {:error, %{code: :not_found}} = Secrets.value(c.p.id, c.foreign.id, "HOOK")
    assert {:error, %{code: :not_found}} = Secrets.value(c.p.id, c.prod.id, "NOPE")

    # the audit row never holds a value
    assert [a] = Repo.all(Entry)
    assert a.op == "secrets.create"
    refute inspect(a) =~ "tok3n"
    refute inspect(a) =~ "staging-value"
  end

  test "names are validated and unique among live secrets; values must belong to the project",
       c do
    admin = member(c, "project_admin")
    assert {:ok, _} = create(c, admin)
    assert {:error, %{code: :conflict}} = create(c, admin)

    for bad <- ["1abc", "a/b", "a.b", String.duplicate("a", 65)] do
      assert {:error, %{code: :invalid_input}} =
               create(c, admin, %{"name" => bad, "values" => %{}})
    end

    assert {:error, %{code: :not_found}} =
             create(c, admin, %{"name" => "X", "values" => %{c.foreign.id => "v"}})

    assert {:error, %{code: :invalid_input}} =
             create(c, admin, %{"name" => "Y", "values" => %{c.prod.id => ""}})

    # nothing of the failed creates was stored
    assert {:ok, %{secrets: [_]}} = Ops.run("secrets.list", admin, %{"project_id" => c.p.id})
  end

  test "rotate adds a version, clears the cache at once, keeps the old one revealable for 24 h",
       c do
    admin = member(c, "project_admin")
    {:ok, _} = create(c, admin)
    # warm the node cache
    assert {:ok, @value} = Secrets.value(c.p.id, c.prod.id, "HOOK")

    assert {:ok, s} =
             Ops.run("secrets.rotate", admin, %{
               "project_id" => c.p.id,
               "name" => "HOOK",
               "env_id" => c.prod.id,
               "value" => "new-prod-value"
             })

    assert %{version: 2} = Enum.find(s.values, &(&1.env_id == c.prod.id))
    assert %{version: 1} = Enum.find(s.values, &(&1.env_id == c.stg.id))
    assert Secrets.value(c.p.id, c.prod.id, "HOOK") == {:ok, "new-prod-value"}

    reveal =
      &Ops.run(
        "secrets.reveal",
        admin,
        Map.merge(%{"project_id" => c.p.id, "name" => "HOOK"}, &1)
      )

    assert {:ok, %{value: "new-prod-value", version: 2}} = reveal.(%{"env_id" => c.prod.id})
    assert {:ok, %{value: @value, version: 1}} = reveal.(%{"env_id" => c.prod.id, "version" => 1})

    # past the grace the old version is gone
    Repo.update_all(from(v in Value, where: v.version == 1 and v.env_id == ^c.prod.id),
      set: [revoked_at: DateTime.add(DateTime.utc_now(), -1)]
    )

    assert {:error, %{code: :not_found}} = reveal.(%{"env_id" => c.prod.id, "version" => 1})

    entries = Repo.all(from(e in Entry, order_by: e.inserted_at))

    assert Enum.map(entries, & &1.op) ==
             ~w(secrets.create secrets.rotate secrets.reveal secrets.reveal)

    refute inspect(entries) =~ "new-prod-value"
    refute inspect(entries) =~ "tok3n"

    rotate = Enum.find(entries, &(&1.op == "secrets.rotate"))
    assert rotate.changes["version"] == [1, 2]
  end

  test "delete erases the values; the name can be reused", c do
    admin = member(c, "project_admin")
    {:ok, s} = create(c, admin)
    assert {:ok, _} = Secrets.value(c.p.id, c.prod.id, "HOOK")
    assert {:ok, _} = Ops.run("secrets.delete", admin, %{"project_id" => c.p.id, "name" => s.id})
    assert Repo.all(Value) == []
    assert {:error, %{code: :not_found}} = Secrets.value(c.p.id, c.prod.id, "HOOK")
    assert {:ok, %{secrets: []}} = Ops.run("secrets.list", admin, %{"project_id" => c.p.id})
    assert {:ok, _} = create(c, admin)
  end

  test "permissions: developers cannot touch secrets; models never pass or see values", c do
    dev = member(c, "developer")
    admin = member(c, "project_admin")

    assert {:error, %{code: :forbidden}} = create(c, dev)
    assert {:error, %{code: :forbidden}} = Ops.run("secrets.list", dev, %{"project_id" => c.p.id})
    {:ok, _} = create(c, admin)

    assert {:error, %{code: :forbidden}} =
             Ops.run("secrets.reveal", dev, %{
               "project_id" => c.p.id,
               "name" => "HOOK",
               "env_id" => c.prod.id
             })

    agent = %Actor{admin | kind: :agent, id: "agt_1", on_behalf_of: admin.id}
    assert {:error, %{code: :input_required}} = create(c, agent, %{"name" => "Z"})

    assert {:error, %{code: :forbidden}} =
             Ops.run("secrets.reveal", agent, %{
               "project_id" => c.p.id,
               "name" => "HOOK",
               "env_id" => c.prod.id
             })

    assert {:ok, %{exposure: [:rest]}} = Ops.fetch("secrets.reveal")
  end

  test "no keyring: storing a value is unavailable, nothing is written", c do
    old = Application.get_env(:ket, Ket.Vault)
    Application.put_env(:ket, Ket.Vault, keys: [])
    on_exit(fn -> Application.put_env(:ket, Ket.Vault, old) end)

    assert {:error, %{code: :unavailable, message: m}} = create(c, member(c, "project_admin"))
    assert m =~ "KET_ENCRYPTION_KEYS"
    assert Repo.all(Ket.Secrets.Secret) == []
  end

  describe "script_egress" do
    test "defaults, update with validation, and the policy cache follows the change", c do
      admin = member(c, "project_admin")
      get = fn -> Ops.run("script_egress.get", admin, %{"project_id" => c.p.id}) end

      assert {:ok, %{block_private_network: false, allow_hosts: [], deny_hosts: []}} = get.()
      assert %{block_private: false, allow: [], deny: []} = EgressPolicy.rules(c.p.id)

      assert {:ok,
              %{block_private_network: true, deny_hosts: ["*.internal.example", "10.0.0.0/8"]}} =
               Ops.run("script_egress.update", admin, %{
                 "project_id" => c.p.id,
                 "block_private_network" => true,
                 "deny_hosts" => [" *.Internal.example", "10.0.0.0/8", "10.0.0.0/8"]
               })

      # omitted fields are kept
      assert {:ok, %{block_private_network: true, allow_hosts: ["api.example.com"]}} =
               Ops.run("script_egress.update", admin, %{
                 "project_id" => c.p.id,
                 "allow_hosts" => ["api.example.com"]
               })

      assert %{block_private: true, allow: [{:host, "api.example.com"}], deny: [_, _]} =
               EgressPolicy.rules(c.p.id)

      assert {:error, %{code: :invalid_input, message: m}} =
               Ops.run("script_egress.update", admin, %{
                 "project_id" => c.p.id,
                 "deny_hosts" => ["a b"]
               })

      assert m =~ "deny_hosts"

      # other project settings survive
      assert Tenancy.get_project(c.p.id).settings["scripts"]["deny_hosts"] == [
               "*.internal.example",
               "10.0.0.0/8"
             ]

      assert {:error, %{code: :forbidden}} =
               Ops.run("script_egress.update", member(c, "developer"), %{
                 "project_id" => c.p.id,
                 "block_private_network" => false
               })

      assert [_, _] = Repo.all(from(e in Entry, where: e.op == "script_egress.update"))
    end
  end

  test "the plaintext cache ignores a put from a read that started before a drop" do
    key = {"prj_cache_gen", "env_x", "NAME"}
    assert {:miss, gen} = Cache.fetch(key)
    Cache.drop("prj_cache_gen")
    Cache.put(key, "replaced", gen)
    assert {:miss, gen2} = Cache.fetch(key)

    Cache.put(key, "current", gen2)
    assert {:ok, "current"} = Cache.fetch(key)
    Cache.drop("prj_cache_gen")
  end
end
