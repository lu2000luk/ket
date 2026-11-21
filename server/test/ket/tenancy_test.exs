defmodule Ket.TenancyTest do
  use Ket.RepoCase, async: true

  alias Ket.{ID, Tenancy}
  alias Ket.Tenancy.Environment

  defp org!(slug \\ "acme"), do: elem(Tenancy.create_org(%{slug: slug, name: "Acme"}), 1)

  defp project!(org, slug \\ "app"),
    do: elem(Tenancy.create_project(%{org_id: org.id, slug: slug, name: "App"}), 1)

  defp env!(project, slug \\ "prod"),
    do:
      elem(
        Tenancy.create_environment(%{
          project_id: project.id,
          slug: slug,
          name: "Prod",
          kind: :production
        }),
        1
      )

  describe "orgs" do
    test "create, get, list, update, delete" do
      assert {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme", settings: %{"a" => 1}})
      assert {:ok, {"org", _}} = ID.decode(org.id)
      assert %{settings: %{"a" => 1}, deleted_at: nil} = Tenancy.get_org(org.id)

      assert {:ok, _} = Tenancy.create_org(%{slug: "aaa", name: "First"})
      assert Enum.map(Tenancy.list_orgs(), & &1.slug) == ["aaa", "acme"]

      assert {:ok, %{name: "Renamed"}} = Tenancy.update_org(org, %{name: "Renamed"})
      assert Tenancy.get_org(org.id).name == "Renamed"

      assert {:ok, _} = Tenancy.delete_org(org)
      assert Tenancy.get_org(org.id) == nil
      assert Enum.map(Tenancy.list_orgs(), & &1.slug) == ["aaa"]
    end

    test "validation and uniqueness" do
      assert {:error, cs} = Tenancy.create_org(%{})
      assert %{slug: ["can't be blank"], name: ["can't be blank"]} = errors_on(cs)
      assert {:error, cs} = Tenancy.create_org(%{slug: "Bad Slug", name: "x"})
      assert %{slug: ["has invalid format"]} = errors_on(cs)

      org!()
      assert {:error, cs} = Tenancy.create_org(%{slug: "acme", name: "again"})
      assert %{slug: ["has already been taken"]} = errors_on(cs)
    end

    test "get with a malformed, wrong-prefix or unknown id is nil" do
      assert Tenancy.get_org("nope") == nil
      assert Tenancy.get_org(ID.generate("prj")) == nil
      assert Tenancy.get_org(ID.generate("org")) == nil
    end
  end

  describe "projects" do
    test "crud scoped to an org" do
      a = org!("a")
      b = org!("b")
      p = project!(a)
      project!(b)

      assert {:ok, %{timezone: "UTC"}} =
               Tenancy.create_project(%{org_id: a.id, slug: "other", name: "O"})

      assert Enum.map(Tenancy.list_projects(a.id), & &1.slug) == ["app", "other"]
      assert Tenancy.get_project(p.id).org_id == a.id

      assert {:ok, %{timezone: "Europe/Rome"}} =
               Tenancy.update_project(p, %{timezone: "Europe/Rome"})

      assert {:ok, _} = Tenancy.delete_project(p)
      assert Tenancy.get_project(p.id) == nil
      assert Enum.map(Tenancy.list_projects(a.id), & &1.slug) == ["other"]
    end

    test "slug is unique per org only; org must exist" do
      a = org!("a")
      project!(a)
      assert {:ok, _} = Tenancy.create_project(%{org_id: org!("b").id, slug: "app", name: "x"})
      assert {:error, cs} = Tenancy.create_project(%{org_id: a.id, slug: "app", name: "x"})
      assert %{slug: ["has already been taken"]} = errors_on(cs)

      # SQLite reports foreign key failures without a constraint name, so Ecto cannot map them to a changeset error
      missing = %{org_id: ID.generate("org"), slug: "z", name: "x"}

      if Ket.Repo.dialect() == :postgres do
        assert {:error, cs} = Tenancy.create_project(missing)
        assert %{org_id: ["does not exist"]} = errors_on(cs)
      else
        assert_raise Ecto.ConstraintError, fn -> Tenancy.create_project(missing) end
      end

      assert {:error, cs} =
               Tenancy.create_project(%{org_id: ID.generate("prj"), slug: "z", name: "x"})

      assert %{org_id: ["is invalid"]} = errors_on(cs)
    end
  end

  describe "review fixes" do
    test "identity link must be another live env of the same project" do
      org = org!()
      p = project!(org)
      other = project!(org, "other")
      env = env!(p)
      sibling = env!(p, "staging")
      foreign = env!(other, "prod")

      msg = ["must be another live environment of the same project"]
      assert {:ok, _} = Tenancy.update_environment(env, %{identity_link_env_id: sibling.id})

      for bad <- [foreign.id, env.id, ID.generate("env")] do
        assert {:error, cs} = Tenancy.update_environment(env, %{identity_link_env_id: bad})
        assert %{identity_link_env_id: ^msg} = errors_on(cs)
      end

      {:ok, _} = Tenancy.delete_environment(sibling)
      assert {:error, cs} = Tenancy.update_environment(env, %{identity_link_env_id: sibling.id})
      assert %{identity_link_env_id: ^msg} = errors_on(cs)

      assert {:error, cs} =
               Tenancy.create_environment(%{
                 project_id: p.id,
                 slug: "x",
                 name: "X",
                 kind: :custom,
                 identity_link_env_id: foreign.id
               })

      assert %{identity_link_env_id: ^msg} = errors_on(cs)
    end

    test "changeset inspect does not print secrets" do
      p = project!(org!())

      cs =
        Environment.create_changeset(%Environment{}, %{
          project_id: p.id,
          slug: "x",
          name: "X",
          kind: :custom
        })

      [%{"secret" => secret}] = cs.changes.identity_secrets
      refute inspect(cs) =~ secret
    end

    test "a project cannot change org" do
      a = org!("a")
      p = project!(a)
      b = org!("b")
      assert {:ok, _} = Tenancy.update_project(p, %{org_id: b.id, name: "N"})
      assert Tenancy.get_project(p.id).org_id == a.id
    end

    test "slugs are reusable after soft delete" do
      org = org!()
      {:ok, _} = Tenancy.delete_org(org)
      org2 = org!()
      p = project!(org2)
      {:ok, _} = Tenancy.delete_project(p)
      p2 = project!(org2)
      env = env!(p2)
      {:ok, _} = Tenancy.delete_environment(env)

      assert {:ok, _} =
               Tenancy.create_environment(%{
                 project_id: p2.id,
                 slug: "prod",
                 name: "P",
                 kind: :production
               })
    end
  end

  describe "environments" do
    test "crud, with an identity secret created with the env" do
      p = project!(org!())

      assert {:ok, env} =
               Tenancy.create_environment(%{
                 project_id: p.id,
                 slug: "prod",
                 name: "P",
                 kind: :production
               })

      assert %{config_version: 0, retention_days: 365, identity_link_env_id: nil} = env
      assert [%{"kid" => kid, "secret" => secret}] = env.identity_secrets
      assert byte_size(Base.url_decode64!(secret, padding: false)) == 32

      assert %{identity_secrets: [%{"kid" => ^kid, "secret" => ^secret}], kind: :production} =
               Tenancy.get_environment(env.id)

      refute inspect(env) =~ secret

      staging = env!(p, "staging")
      assert Enum.map(Tenancy.list_environments(p.id), & &1.slug) == ["prod", "staging"]

      attrs = %{
        retention_days: 30,
        identity_link_env_id: env.id,
        kind: "custom",
        identity_secrets: []
      }

      assert {:ok, updated} = Tenancy.update_environment(staging, attrs)
      assert %{retention_days: 30, kind: :custom} = updated
      # secrets are not updatable through update_environment
      assert updated.identity_secrets == staging.identity_secrets
      assert Tenancy.get_environment(staging.id).identity_link_env_id == env.id

      assert {:ok, _} = Tenancy.delete_environment(staging)
      assert Enum.map(Tenancy.list_environments(p.id), & &1.slug) == ["prod"]
    end

    test "validation" do
      p = project!(org!())

      assert {:error, cs} =
               Tenancy.create_environment(%{project_id: p.id, slug: "x", name: "x", kind: :nope})

      assert %{kind: ["is invalid"]} = errors_on(cs)
      assert {:error, cs} = Tenancy.create_environment(%{slug: "x", name: "x", kind: :custom})
      assert %{project_id: ["can't be blank"]} = errors_on(cs)

      env!(p)

      assert {:error, cs} =
               Tenancy.create_environment(%{
                 project_id: p.id,
                 slug: "prod",
                 name: "x",
                 kind: :custom
               })

      assert %{slug: ["has already been taken"]} = errors_on(cs)
    end

    test "the kind CHECK is enforced by the database" do
      p = project!(org!())
      {:ok, {_, id}} = ID.decode(ID.generate("env"))
      {:ok, project_id} = ID.decode(p.id, "prj")
      now = DateTime.utc_now()

      row = %{
        id: id,
        project_id: project_id,
        slug: "x",
        name: "x",
        kind: "bogus",
        identity_secrets: [],
        inserted_at: now,
        updated_at: now
      }

      assert catch_error(Repo.insert_all("environments", [row]))
      # a pg failure aborts the sandbox transaction, so nothing more runs here
    end

    test "the api_keys.kind CHECK is enforced by the database" do
      org = org!()
      {:ok, org_id} = ID.decode(org.id, "org")
      {:ok, {_, id}} = ID.decode(ID.generate("env"))
      now = DateTime.utc_now()

      row = %{
        id: id,
        org_id: org_id,
        kind: "bogus",
        name: "k",
        display_prefix: "x",
        token_hash: "h",
        scopes: ["all"],
        inserted_at: now
      }

      assert catch_error(Repo.insert_all("api_keys", [row]))
    end
  end

  describe "clients" do
    test "platform must be a live key of the project's platform registry" do
      p = project!(org!())
      mk = &Tenancy.create_client(%{project_id: p.id, slug: &1, platform: &2})

      assert {:error, _} = mk.("a", "kiosk")
      {:ok, _} = Tenancy.upsert_registry(p.id, %{kind: "platform", key: "kiosk", label: "Kiosk"})
      assert {:ok, _} = mk.("a", "kiosk")
      {:ok, _} = Tenancy.archive_registry(p.id, :platform, "kiosk")
      assert {:error, cs} = mk.("b", "kiosk")
      assert %{platform: ["is not a registered platform"]} = errors_on(cs)
    end

    test "crud (hard delete)" do
      p = project!(org!())
      assert {:ok, c} = Tenancy.create_client(%{project_id: p.id, slug: "web", platform: "web"})
      assert {:ok, {"cli", _}} = ID.decode(c.id)
      assert Tenancy.get_client(c.id).platform == "web"
      assert {:ok, _} = Tenancy.create_client(%{project_id: p.id, slug: "ios", platform: "ios"})
      assert Enum.map(Tenancy.list_clients(p.id), & &1.slug) == ["ios", "web"]
      assert {:ok, %{platform: "server"}} = Tenancy.update_client(c, %{platform: "server"})
      assert {:ok, _} = Tenancy.delete_client(c)
      assert Tenancy.get_client(c.id) == nil
    end

    test "validation" do
      p = project!(org!())

      assert {:error, cs} =
               Tenancy.create_client(%{project_id: p.id, slug: "web", platform: "fax"})

      assert %{platform: ["is not a registered platform"]} = errors_on(cs)
      assert {:ok, _} = Tenancy.create_client(%{project_id: p.id, slug: "web", platform: "web"})

      assert {:error, cs} =
               Tenancy.create_client(%{project_id: p.id, slug: "web", platform: "ios"})

      assert %{slug: ["has already been taken"]} = errors_on(cs)
    end
  end

  describe "members, keys and audit tables" do
    test "schemas insert and read back" do
      org = org!()
      env = env!(project!(org))

      member = Repo.insert!(%Ket.Tenancy.Member{email: "a@b.c", totp_secret: <<1, 2, 3>>})
      Repo.insert!(%Ket.Tenancy.Membership{org_id: org.id, member_id: member.id, role: "owner"})

      Repo.insert!(%Ket.Tenancy.ProjectGrant{
        project_id: env.project_id,
        member_id: member.id,
        role: "developer"
      })

      key = %Ket.Keys.Key{
        org_id: org.id,
        env_id: env.id,
        kind: :sk,
        name: "k",
        display_prefix: "ket_sk_abcde",
        token_hash: :crypto.hash(:sha256, "t"),
        created_by: member.id
      }

      key = Repo.insert!(key)

      assert %{scopes: ["all"], kind: :sk, token_hash: <<_::256>>} =
               Repo.get!(Ket.Keys.Key, key.id)

      Repo.insert!(%{
        key
        | id: nil,
          token_hash: :crypto.hash(:sha256, "u"),
          scopes: ["flags:read"]
      })

      assert Repo.exists?(from k in Ket.Keys.Key, where: k.scopes == ^["flags:read"])

      audit =
        Repo.insert!(%Ket.Audit.Entry{
          org_id: org.id,
          actor_kind: "member",
          actor_id: member.id,
          op: "orgs.create",
          resource_type: "org",
          changes: %{"name" => [nil, "Acme"]}
        })

      assert %{changes: %{"name" => [nil, "Acme"]}} = Repo.get!(Ket.Audit.Entry, audit.id)
    end
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
