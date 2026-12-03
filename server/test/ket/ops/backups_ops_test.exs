defmodule Ket.Ops.BackupsOpsTest do
  # Ops backups.create / backups.list / backups.get (13 §10, #251): the catalog row, the queued run, one backup at a
  # time, instance scope for instance admins only, the passphrase never stored in plaintext.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Backups.Format
  alias Ket.Backups.Jobs.Create
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.BackupFixtures

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    prev = Application.get_env(:ket, Ket.Backups)
    staging = BackupFixtures.staging()
    Application.put_env(:ket, Ket.Backups, staging_dir: staging)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Backups, prev),
        else: Application.delete_env(:ket, Ket.Backups)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    member = fn email, role, grant ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      if grant, do: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: grant})
      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    end

    %{
      staging: staging,
      org: org.id,
      p: p.id,
      env: env.id,
      owner: member.("o@b.c", "owner", nil),
      padmin: member.("pa@b.c", "member", "project_admin"),
      dev: member.("d@b.c", "member", "developer")
    }
  end

  defp job_args, do: Repo.one!(from(j in Oban.Job, where: j.queue == "backups", select: j.args))

  test "create queues one run; get and list follow it to ok", c do
    assert {:ok, out} =
             Ops.run("backups.create", c.owner, %{
               "org_id" => c.org,
               "scope" => "env",
               "env_id" => c.env,
               "include" => %{"analytics" => "skip"},
               "encryption" => "none"
             })

    assert %{status: "running", scope: "env", env_id: env, project_id: prj} = out
    assert env == c.env and prj == c.p
    assert "bkp_" <> _ = out.id

    # one at a time
    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("backups.create", c.owner, %{"org_id" => c.org, "scope" => "org"})

    assert %{"backup_id" => id} = args = job_args()
    assert id == out.id
    assert :ok = Create.perform(%Oban.Job{args: args})

    assert {:ok, got} = Ops.run("backups.get", c.owner, %{"org_id" => c.org, "backup_id" => id})
    assert got.status == "ok" and got.consistency == "strict" and got.location == id <> ".ketbak"
    assert got.header["contents"]["appDb"]["rows"] > 0
    assert File.exists?(Path.join(c.staging, got.location))

    assert {:ok, %{backups: [listed], next: nil}} =
             Ops.run("backups.list", c.owner, %{"org_id" => c.org, "status" => "ok"})

    assert listed.id == id

    assert {:ok, %{backups: []}} =
             Ops.run("backups.list", c.owner, %{"org_id" => c.org, "status" => "failed"})

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("backups.get", c.owner, %{"org_id" => c.org, "backup_id" => "bkp_nope"})
  end

  test "the passphrase reaches the job wrapped, never in plaintext", c do
    pw = "correct horse battery staple"

    assert {:ok, out} =
             Ops.run("backups.create", c.owner, %{
               "org_id" => c.org,
               "scope" => "instance",
               "encryption" => "passphrase",
               "passphrase" => pw,
               "include" => %{"analytics" => "skip", "objects" => false}
             })

    args = job_args()
    refute inspect(args) =~ pw
    assert is_binary(args["passphrase_enc"])
    refute Map.has_key?(args["spec"], "passphrase")
    assert :ok = Create.perform(%Oban.Job{args: args})

    {:ok, got} = Ops.run("backups.get", c.owner, %{"org_id" => c.org, "backup_id" => out.id})
    assert got.status == "ok" and got.header["encrypted"] == true

    path = Path.join(c.staging, got.location)
    assert {:ok, %{deep: true}} = Format.verify(path, deep: true, passphrase: pw)
  end

  test "instance scope and local destinations need instance admin; scopes are checked", c do
    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("backups.create", c.padmin, %{"org_id" => c.org, "scope" => "instance"})

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("backups.create", c.padmin, %{
               "org_id" => c.org,
               "scope" => "project",
               "project_id" => c.p,
               "destination" => %{"kind" => "local", "path" => "/mnt/b"}
             })

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("backups.create", c.dev, %{
               "org_id" => c.org,
               "scope" => "env",
               "env_id" => c.env
             })

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("backups.create", c.owner, %{"org_id" => c.org, "scope" => "env"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("backups.create", c.owner, %{
               "org_id" => c.org,
               "scope" => "env",
               "env_id" => c.env,
               "encryption" => "passphrase",
               "passphrase" => "short"
             })

    assert {:ok, %{scope: "project"}} =
             Ops.run("backups.create", c.padmin, %{
               "org_id" => c.org,
               "scope" => "project",
               "project_id" => c.p
             })
  end
end
