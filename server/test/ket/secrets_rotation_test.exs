defmodule Ket.SecretsRotationTest do
  # Secret value rotation (03 §11: versions, 24 h grace, revoke, purge) and keyring rotation (01 §13: prepend a key,
  # vault.rewrap, drop the old key), with the vault.status / vault.rewrap Ops. Touches the :ket Vault env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Secrets, Tenancy, Vault}
  alias Ket.Secrets.{Cache, Value}
  alias Ket.Secrets.Jobs.Rewrap
  alias Ket.Tenancy.{Member, Membership}

  @test_key {"test", :binary.copy(<<9>>, 32)}
  @k2 {"k2", :binary.copy(<<2>>, 32)}

  setup do
    old = Application.get_env(:ket, Vault)
    on_exit(fn -> Application.put_env(:ket, Vault, old) end)
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "prod",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "owner#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "owner"})
    owner = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org, p: p, prod: prod, owner: owner, t: %{org_id: org.id, project_id: p.id}}
  end

  defp keys(list), do: Application.put_env(:ket, Vault, keys: list)

  defp revoke_all_now(secret_id) do
    past = DateTime.add(DateTime.utc_now(), -1)

    Repo.update_all(
      from(v in Value, where: v.secret_id == ^secret_id and not is_nil(v.revoked_at)),
      set: [revoked_at: past]
    )
  end

  test "rotation adds versions; the replaced one is readable for its grace, then revoked and purged",
       c do
    {:ok, s} = Secrets.create(c.t, %{name: "API", values: %{c.prod.id => "value-one"}}, "t")

    {:ok, _, %{version: 2, previous_version: 1}} =
      Secrets.rotate(c.p.id, "API", c.prod.id, "value-two", "t")

    {:ok, _, %{version: 3, previous_version: 2}} =
      Secrets.rotate(c.p.id, "API", c.prod.id, "value-three", "t")

    # every reader gets the newest; replaced versions stay revealable during the grace
    assert Secrets.value(c.p.id, c.prod.id, "API") == {:ok, "value-three"}
    assert Secrets.reveal(c.p.id, "API", c.prod.id) == {:ok, "value-three", 3}
    assert Secrets.reveal(c.p.id, "API", c.prod.id, 1) == {:ok, "value-one", 1}
    assert [%{version: 3}] = Secrets.versions([s.id])[s.id]

    # grace over: revoked, then erased by the daily job (the current version stays)
    revoke_all_now(s.id)
    assert {:error, %Ket.Error{code: :not_found}} = Secrets.reveal(c.p.id, "API", c.prod.id, 2)
    assert :ok = Rewrap.perform(%Oban.Job{args: %{}})
    assert Repo.all(from(v in Value, select: v.version)) == [3]

    # numbering continues after a purge
    {:ok, _, %{version: 4}} = Secrets.rotate(c.p.id, "API", c.prod.id, "value-four", "t")
  end

  test "revoke_previous ends the grace at once (a leaked value)", c do
    {:ok, _} = Secrets.create(c.t, %{name: "LEAK", values: %{c.prod.id => "leaked-value"}}, "t")

    assert {:ok, %{values: [%{version: 2}]}} =
             Ops.run("secrets.rotate", c.owner, %{
               "project_id" => c.p.id,
               "name" => "LEAK",
               "env_id" => c.prod.id,
               "value" => "fresh-value",
               "revoke_previous" => true
             })

    assert {:error, %Ket.Error{code: :not_found}} = Secrets.reveal(c.p.id, "LEAK", c.prod.id, 1)
    assert Secrets.purge_revoked() == 1
  end

  test "keyring rotation: prepend, rewrap every value, drop the old key", c do
    keys([@test_key])
    {:ok, a} = Secrets.create(c.t, %{name: "A", values: %{c.prod.id => "alpha-value"}}, "t")
    {:ok, _} = Secrets.create(c.t, %{name: "B", values: %{c.prod.id => "beta-value"}}, "t")
    {:ok, _, _} = Secrets.rotate(c.p.id, "A", c.prod.id, "alpha-value-2", "t")
    assert Enum.uniq(Repo.all(from(v in Value, select: v.kid))) == ["test"]

    # prepend k2: new values use it, old ones still read
    keys([@k2, @test_key])
    {:ok, _} = Secrets.create(c.t, %{name: "C", values: %{c.prod.id => "gamma-value"}}, "t")
    assert Secrets.reveal(c.p.id, "A", c.prod.id) == {:ok, "alpha-value-2", 2}

    assert {:ok, st} = Ops.run("vault.status", c.owner, %{"org_id" => c.org.id})
    assert %{backend: "keyring", active_kid: "k2", keyring: ["k2", "test"], kms: nil} = st
    assert st.rewrap_pending == 3 and st.unreadable == 0

    assert [
             %{kid: "k2", values: 1, current: true},
             %{kid: "test", values: 3, current: false, known: true}
           ] =
             st.kids

    # the job: batches until done; payload bytes are untouched (same ciphertext after the key header)
    before =
      Repo.one(
        from(v in Value, where: v.secret_id == ^a.id and v.version == 1, select: v.ciphertext)
      )

    assert Rewrap.run(%{rewrapped: 0, failed: 0, remaining: 0}) == %{
             rewrapped: 3,
             failed: 0,
             remaining: 0
           }

    after_ =
      Repo.one(
        from(v in Value, where: v.secret_id == ^a.id and v.version == 1, select: v.ciphertext)
      )

    assert binary_part(before, 66, byte_size(before) - 66) ==
             binary_part(after_, 64, byte_size(after_) - 64)

    assert Enum.uniq(Repo.all(from(v in Value, select: v.kid))) == ["k2"]
    assert Secrets.rewrap(10) == %{rewrapped: 0, failed: 0, remaining: 0}

    # drop the old key: everything still reads
    keys([@k2])
    Cache.drop(c.p.id)
    assert Secrets.reveal(c.p.id, "A", c.prod.id, 1) == {:ok, "alpha-value", 1}
    assert Secrets.value(c.p.id, c.prod.id, "B") == {:ok, "beta-value"}

    assert {:ok, %{rewrap_pending: 0, unreadable: 0}} =
             Ops.run("vault.status", c.owner, %{"org_id" => c.org.id})

    # a key dropped too early: the values are unreadable and counted
    keys([{"k3", :binary.copy(<<3>>, 32)}])
    assert {:error, %Ket.Error{code: :unavailable}} = Secrets.reveal(c.p.id, "B", c.prod.id)

    assert {:ok, %{unreadable: 4, rewrap_pending: 0}} =
             Ops.run("vault.status", c.owner, %{"org_id" => c.org.id})

    # rewrap leaves unknown kids alone
    assert Secrets.rewrap(10) == %{rewrapped: 0, failed: 0, remaining: 0}
  end

  test "no keyring: storing a value is unavailable, status says so", c do
    keys([])

    assert {:error, %Ket.Error{code: :unavailable}} =
             Secrets.create(c.t, %{name: "X", values: %{c.prod.id => "some-value"}}, "t")

    assert {:ok, %{backend: nil, active_kid: nil}} =
             Ops.run("vault.status", c.owner, %{"org_id" => c.org.id})
  end

  test "vault.status and vault.rewrap need instance:admin; rewrap queues one job", c do
    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(true, Ket.Application.jobs()), :queues, [])}
    )

    dev = Repo.insert!(%Member{email: "dev#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: dev.id, role: "member"})
    member = %Actor{kind: :member, id: dev.id, org_id: c.org.id}

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("vault.status", member, %{"org_id" => c.org.id})

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("vault.rewrap", member, %{"org_id" => c.org.id})

    assert {:ok, %{job_id: id, rewrap_pending: 0}} =
             Ops.run("vault.rewrap", c.owner, %{"org_id" => c.org.id})

    assert {:ok, %{job_id: ^id}} = Ops.run("vault.rewrap", c.owner, %{"org_id" => c.org.id})
  end
end
