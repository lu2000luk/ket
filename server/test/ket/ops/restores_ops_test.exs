defmodule Ket.Ops.RestoresOpsTest do
  # Ops restores.* and maintenance.* (13 §10, #253): a queued dry run followed to ok through its job, the
  # passphrase wrapped in the job, confirmation_required for agent and MCP actors, instance admin for empty mode,
  # the typed confirmation of skip_pre_restore, cancel of a queued restore only.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Backups.Jobs.{Create, Restore}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.BackupFixtures

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    prev = Application.get_env(:ket, Ket.Backups)
    Application.put_env(:ket, Ket.Backups, staging_dir: BackupFixtures.staging())

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Backups, prev),
        else: Application.delete_env(:ket, Ket.Backups)

      Ket.Maintenance.apply_state(%{instance: nil, envs: %{}})
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "Stg", kind: :staging})

    member = fn email, role, grant ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      if grant, do: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: grant})
      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    end

    owner = member.("o@b.c", "owner", nil)

    {:ok, bkp} =
      Ops.run("backups.create", owner, %{
        "org_id" => org.id,
        "scope" => "env",
        "env_id" => env.id,
        "include" => %{"analytics" => "skip"},
        "encryption" => "none"
      })

    :ok = Create.perform(%Oban.Job{args: job("Ket.Backups.Jobs.Create")})

    %{
      org: org.id,
      env: env.id,
      bkp: bkp.id,
      owner: owner,
      padmin: member.("pa@b.c", "member", "project_admin")
    }
  end

  defp job(worker),
    do:
      Repo.one!(
        from(j in Oban.Job,
          where: j.worker == ^worker,
          order_by: [desc: j.id],
          limit: 1,
          select: j.args
        )
      )

  defp model(c, kind),
    do: %Actor{kind: kind, id: "key_x", org_id: c.org, on_behalf_of: c.owner.id}

  test "a dry run is queued and followed to ok; get and list show its report", c do
    input = %{"org_id" => c.org, "backup_id" => c.bkp, "mode" => "dry_run"}

    assert {:ok, %{status: "validating", mode: "dry_run", id: "rst_" <> _ = id}} =
             Ops.run("restores.create", c.owner, input)

    assert :ok = Restore.perform(%Oban.Job{args: job("Ket.Backups.Jobs.Restore")})

    assert {:ok, %{status: "ok", report: report}} =
             Ops.run("restores.get", c.owner, %{"org_id" => c.org, "restore_id" => id})

    assert %{"kept" => 1} = report["tables"]["app_db/environments"]

    assert {:ok, %{restores: [%{id: ^id}]}} =
             Ops.run("restores.list", c.owner, %{"org_id" => c.org})

    # finished: not cancellable
    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("restores.cancel", c.owner, %{"org_id" => c.org, "restore_id" => id})
  end

  test "agent and MCP actors get confirmation_required for restores and maintenance", c do
    for kind <- [:agent, :mcp] do
      assert {:error, %Ket.Error{code: :confirmation_required}} =
               Ops.run("restores.create", model(c, kind), %{
                 "org_id" => c.org,
                 "backup_id" => c.bkp,
                 "mode" => "dry_run"
               })

      assert {:error, %Ket.Error{code: :confirmation_required}} =
               Ops.run("maintenance.set", model(c, kind), %{
                 "org_id" => c.org,
                 "scope" => "env",
                 "env_id" => c.env,
                 "on" => true
               })
    end

    assert Repo.aggregate(Ket.Backups.RestoreRun, :count) == 0
    refute Ket.Maintenance.active?()
  end

  test "empty mode needs instance admin; skip_pre_restore needs the typed scope; cancel while queued",
       c do
    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("restores.create", c.padmin, %{
               "org_id" => c.org,
               "backup_id" => c.bkp,
               "mode" => "empty"
             })

    replace = %{
      "org_id" => c.org,
      "backup_id" => c.bkp,
      "mode" => "replace",
      "scope" => "env",
      "env_id" => c.env,
      "skip_pre_restore" => true
    }

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("restores.create", c.owner, replace)

    assert {:ok, %{id: id, status: "validating"}} =
             Ops.run("restores.create", c.owner, Map.put(replace, "confirm_scope", c.env))

    # one restore at a time
    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("restores.create", c.owner, Map.put(replace, "confirm_scope", c.env))

    assert {:ok, %{status: "cancelled"}} =
             Ops.run("restores.cancel", c.owner, %{"org_id" => c.org, "restore_id" => id})

    assert {:error, "restore " <> _} =
             Restore.perform(%Oban.Job{args: job("Ket.Backups.Jobs.Restore")})
  end

  test "a non-admin's restore without scope stays in its org; endpoint= needs instance admin; resume keeps its mode",
       c do
    # an instance backup catalogued under this org: the header's scope is the instance
    {:ok, inst} =
      Ops.run("backups.create", c.owner, %{
        "org_id" => c.org,
        "scope" => "instance",
        "include" => %{"analytics" => "skip"},
        "encryption" => "none"
      })

    :ok = Create.perform(%Oban.Job{args: job("Ket.Backups.Jobs.Create")})

    # backups:admin without instance:admin (a scoped token)
    scoped = %{c.owner | scopes: ["backups:admin", "backups:read"]}

    assert {:ok, %{id: id}} =
             Ops.run("restores.create", scoped, %{
               "org_id" => c.org,
               "backup_id" => inst.id,
               "mode" => "dry_run"
             })

    assert {:error, "restoring the instance scope" <> _} =
             Restore.perform(%Oban.Job{args: job("Ket.Backups.Jobs.Restore")})

    assert %{status: "failed"} = Repo.get!(Ket.Backups.RestoreRun, id)

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("restores.create", scoped, %{
               "org_id" => c.org,
               "url" => "s3://b/k.ketbak?endpoint=http://10.0.0.1:9000",
               "mode" => "dry_run"
             })

    # resume with another mode is refused
    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("restores.create", c.owner, %{
               "org_id" => c.org,
               "backup_id" => inst.id,
               "mode" => "replace",
               "resume_id" => id
             })
  end

  test "maintenance.set and maintenance.get by a member", c do
    assert {:ok, %{envs: envs}} =
             Ops.run("maintenance.set", c.owner, %{
               "org_id" => c.org,
               "scope" => "env",
               "env_id" => c.env,
               "on" => true,
               "reason" => "fix"
             })

    assert %{"reason" => "fix"} = envs[c.env]
    assert {:ok, %{envs: got}} = Ops.run("maintenance.get", c.owner, %{"org_id" => c.org})
    assert got[c.env]["by"] == "member:" <> c.owner.id

    assert {:ok, %{envs: envs}} =
             Ops.run("maintenance.set", c.owner, %{
               "org_id" => c.org,
               "scope" => "env",
               "env_id" => c.env,
               "on" => false
             })

    assert envs == %{}
  end
end
