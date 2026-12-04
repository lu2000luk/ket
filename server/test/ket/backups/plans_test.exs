defmodule Ket.Backups.PlansTest do
  # Backup destinations and plans (13 §6, §7, #252) against Ket.Test.FakeS3: integrations.test probes each kind
  # (s3, r2, hf_bucket); a plan to an HF bucket runs, uploads, verifies, emits its events, downloads with Range,
  # rescans and deletes; GFS retention over a simulated year and never after a failed run; the minute tick; the
  # backup.age and backup.failed alert metrics; the Ops in REST and MCP. Oban and the app env are node-global.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, AlertRules, Ops, Tenancy}
  alias Ket.AlertRules.{Incident, NodeMetrics, Rule}
  alias Ket.Backups.{Backup, Format, Lifecycle, Plan, Plans, Retention}
  alias Ket.Backups.Jobs.{Create, Tick}
  alias Ket.Ops.Catalog
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.{BackupFixtures, FakeS3}
  alias Ket.Webhooks.Dispatch

  @nodes :backup_plans_test_nodes

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    start_supervised!({NodeMetrics, name: @nodes, every: false, subscribe: false, events: false})

    prev = {Application.get_env(:ket, Ket.Backups), Application.get_env(:ket, Ket.ObjectStore)}
    staging = BackupFixtures.staging()
    Application.put_env(:ket, Ket.Backups, staging_dir: staging)

    Application.put_env(:ket, Ket.ObjectStore,
      allow_hosts: ["localhost", "127.0.0.1"],
      retry_base_ms: 1
    )

    on_exit(fn ->
      {b, o} = prev

      if b,
        do: Application.put_env(:ket, Ket.Backups, b),
        else: Application.delete_env(:ket, Ket.Backups)

      if o,
        do: Application.put_env(:ket, Ket.ObjectStore, o),
        else: Application.delete_env(:ket, Ket.ObjectStore)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    %{
      org: org.id,
      staging: staging,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    }
  end

  defp run(c, op, input), do: Ops.run(op, c.owner, Map.put(input, "org_id", c.org))

  defp fake(mode) do
    f = FakeS3.start(mode: mode)
    on_exit(fn -> FakeS3.stop(f) end)
    f
  end

  defp config("s3", f, bucket),
    do: %{"bucket" => bucket, "endpoint" => f.endpoint, "path_style" => true}

  defp config("r2", f, bucket),
    do: %{"bucket" => bucket, "account_id" => "acc", "endpoint" => f.endpoint}

  defp config("hf_bucket", f, bucket),
    do: %{"bucket" => bucket, "namespace" => "ns", "endpoint" => f.endpoint}

  defp creds, do: %{"access_key_id" => "AKTEST", "secret_access_key" => "fake-secret"}

  defp jobs(worker), do: Repo.all(from(j in Oban.Job, where: j.worker == ^worker, select: j.args))

  defp job_args(id), do: Enum.find(jobs("Ket.Backups.Jobs.Create"), &(&1["backup_id"] == id))

  defp events(type), do: Enum.filter(jobs("Ket.Webhooks.Dispatch"), &(&1["type"] == type))

  describe "integration kinds" do
    for {kind, mode} <- [{"s3", :plain}, {"r2", :r2}, {"hf_bucket", :hf}] do
      test "integrations.test probes #{kind}: write, read, delete, multipart, abort; a missing bucket",
           c do
        f = fake(unquote(mode))
        kind = unquote(kind)

        assert {:ok, %{ok: true, details: %{"multipart" => true}}} =
                 run(c, "integrations.test", %{
                   "kind" => kind,
                   "config" => config(kind, f, "ket"),
                   "credentials" => creds()
                 })

        assert FakeS3.objects(f) == %{} and FakeS3.uploads(f) == %{}
        ops = f |> FakeS3.log() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

        assert Enum.all?(
                 ~w(put_object get_object delete create upload_part complete abort)a,
                 &(&1 in ops)
               )

        assert {:ok, %{ok: false, error: "the bucket does not exist: create it first (private)"}} =
                 run(c, "integrations.test", %{
                   "kind" => kind,
                   "config" => config(kind, f, "missing"),
                   "credentials" => creds()
                 })
      end
    end

    test "the kinds are listed under backups with the backup_target capability", c do
      assert {:ok, %{kinds: kinds}} =
               run(c, "integrations.kinds", %{"capability" => "backup_target"})

      assert kinds |> Enum.map(& &1.kind) |> Enum.sort() == ~w(hf_bucket r2 s3)
    end
  end

  describe "a plan to an HF bucket" do
    setup c do
      f = fake(:hf)

      {:ok, _} =
        run(c, "integrations.create", %{
          "name" => "hf-backups",
          "kind" => "hf_bucket",
          "config" => config("hf_bucket", f, "ket"),
          "credentials" => creds()
        })

      {:ok, plan} =
        run(c, "backup_plans.create", %{
          "scope" => "org",
          "name" => "nightly",
          "destination" => %{
            "kind" => "integration",
            "integration_id" => "hf-backups",
            "prefix" => "ket-backups"
          },
          "include" => %{"analytics" => "skip"},
          "encryption" => "none",
          "schedule" => "0 2 * * *",
          "verify" => %{"after_upload" => "full"}
        })

      %{fake: f, plan: plan}
    end

    test "run, upload, verify, events, download with Range, rescan, delete", c do
      assert %{schedule: "0 2 * * *", retention: %{"daily" => 7}, next_run_at: next} = c.plan
      assert is_binary(next)

      assert {:ok, %{id: id, status: "running", plan_id: plan_id}} =
               run(c, "backup_plans.run_now", %{"plan_id" => c.plan.id})

      assert plan_id == c.plan.id
      assert :ok = Create.perform(%Oban.Job{args: job_args(id)})

      assert {:ok, got} = run(c, "backups.get", %{"backup_id" => id})
      assert %{status: "ok", verify_level: "full", verify_status: "ok", location: location} = got
      assert location =~ ~r"\Aket-backups/acme/\d{4}/\d{2}/#{id}\.ketbak\z"
      data = FakeS3.objects(c.fake)["ket/" <> location]
      assert byte_size(data) == got.processed_bytes + Format.region_size()
      refute File.exists?(Path.join(c.staging, id <> ".ketbak"))

      assert [%{"object" => %{"backup_id" => ^id, "name" => "nightly"}}] =
               events("backup.succeeded")

      # the plan shows its last run
      assert {:ok, %{last_backup: %{id: ^id, status: "ok"}}} =
               run(c, "backup_plans.get", %{"plan_id" => c.plan.id})

      # a presigned download streamed from the bucket, resumed with Range
      assert {:ok, %{url: url, size: size}} = run(c, "backups.download", %{"backup_id" => id})
      assert size == byte_size(data)
      [_, token] = String.split(url, "/api/v1/objects/")
      first = get(token, "bytes=0-99")
      assert first.status == 206 and first.resp_body == binary_part(data, 0, 100)
      assert Plug.Conn.get_resp_header(first, "content-range") == ["bytes 0-99/#{size}"]
      rest = get(token, "bytes=100-")
      assert rest.status == 206 and first.resp_body <> rest.resp_body == data
      assert get(token, nil).resp_body == data

      assert {:ok, %{verify_status: "ok", verify_level: "header"}} =
               run(c, "backups.verify", %{"backup_id" => id, "level" => "header"})

      assert {:ok, %{header: %{"contents" => _}}} =
               run(c, "backups.inspect", %{"backup_id" => id})

      # a copy the catalog does not know is discovered
      FakeS3.put(c.fake, "ket", "ket-backups/copied/old.ketbak", data)
      FakeS3.put(c.fake, "ket", "ket-backups/notes.txt", "not a backup")

      assert {:ok, %{files: 2, added: 1}} =
               run(c, "backup_plans.rescan", %{"plan_id" => c.plan.id})

      assert {:ok, %{added: 0}} = run(c, "backup_plans.rescan", %{"plan_id" => c.plan.id})

      found = Repo.one!(from(b in Backup, where: b.source == "discovered"))
      assert found.location == "ket-backups/copied/old.ketbak" and found.status == "ok"

      assert {:ok, %{status: "deleted"}} = run(c, "backups.delete", %{"backup_id" => found.id})
      refute Map.has_key?(FakeS3.objects(c.fake), "ket/ket-backups/copied/old.ketbak")

      assert {:ok, %{plans: [%{id: pid}], next: nil}} = run(c, "backup_plans.list", %{})
      assert pid == c.plan.id
    end

    test "an upload failure fails the run, emits backup.failed and keeps every older backup", c do
      FakeS3.fail(c.fake, :put_object, 100, 500)
      assert {:ok, %{id: id}} = run(c, "backup_plans.run_now", %{"plan_id" => c.plan.id})
      assert {:error, _} = Create.perform(%Oban.Job{args: job_args(id)})
      assert %{status: "failed", error: error} = Repo.get!(Backup, id)
      assert error =~ "object store"
      assert [%{"object" => %{"backup_id" => ^id}}] = events("backup.failed")
      refute File.exists?(Path.join(c.staging, id <> ".ketbak"))
    end

    test "update, disable, delete", c do
      assert {:ok, %{schedule: nil, next_run_at: nil}} =
               run(c, "backup_plans.update", %{"plan_id" => c.plan.id, "schedule" => ""})

      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(c, "backup_plans.update", %{
                 "plan_id" => c.plan.id,
                 "retention" => %{"keep_last" => 0, "daily" => 0, "weekly" => 0, "monthly" => 0}
               })

      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(c, "backup_plans.update", %{"plan_id" => c.plan.id, "schedule" => "every day"})

      assert {:ok, %{enabled: false}} =
               run(c, "backup_plans.update", %{"plan_id" => c.plan.id, "enabled" => false})

      assert {:ok, _} = run(c, "backup_plans.delete", %{"plan_id" => c.plan.id})

      assert {:error, %Ket.Error{code: :not_found}} =
               run(c, "backup_plans.get", %{"plan_id" => c.plan.id})
    end
  end

  defp get(token, range) do
    conn = Plug.Test.conn(:get, "/api/v1/objects/" <> token)
    conn = if range, do: Plug.Conn.put_req_header(conn, "range", range), else: conn
    KetWeb.Objects.call(conn, token)
  end

  describe "retention" do
    # a daily backup at 02:00 UTC through 2026; on 2026-12-31 the defaults (keep_last 3, daily 7, weekly 4,
    # monthly 6) keep Dec 25-31, the Sundays Dec 20 and 13 (ISO weeks), and the month ends Jul-Nov
    @kept ~w(2026-12-31 2026-12-30 2026-12-29 2026-12-28 2026-12-27 2026-12-26 2026-12-25 2026-12-20 2026-12-13
             2026-11-30 2026-10-31 2026-09-30 2026-08-31 2026-07-31)

    defp year,
      do:
        for(
          d <- Date.range(~D[2026-01-01], ~D[2026-12-31]),
          do: DateTime.new!(d, ~T[02:00:00.000000], "Etc/UTC")
        )

    test "keep/3 over a simulated year" do
      backups = for at <- year(), do: %{id: Date.to_iso8601(DateTime.to_date(at)), at: at}
      assert backups |> Retention.keep(Retention.defaults()) |> Enum.sort(:desc) == @kept

      yearly =
        Retention.keep(backups, %{
          "keep_last" => 1,
          "daily" => 0,
          "weekly" => 0,
          "monthly" => 0,
          "yearly" => 3
        })

      assert MapSet.to_list(yearly) == ["2026-12-31"]

      # days count in the plan's zone: 02:00 UTC is still the previous day in New York
      ny =
        Retention.keep(
          backups,
          %{"keep_last" => 0, "daily" => 1, "weekly" => 0, "monthly" => 0},
          "America/New_York"
        )

      assert MapSet.to_list(ny) == ["2026-12-31"]
    end

    test "prune expires the rest, never after a failed run, and leaves manual backups alone", c do
      {:ok, plan} =
        Plans.create(
          %{kind: :org, org_id: c.org},
          %{
            "name" => "daily",
            "destination" => %{"kind" => "staging"},
            "encryption" => "none",
            "schedule" => "0 2 * * *"
          },
          "test"
        )

      rows =
        for at <- year() do
          %{
            id: Ket.ID.generate("bkp"),
            plan_id: plan.id,
            org_id: c.org,
            scope: "org",
            source: "schedule",
            status: "ok",
            destination: %{"kind" => "staging"},
            started_at: at,
            finished_at: at,
            created_by: "test"
          }
        end

      Repo.insert_all(Backup, rows)

      manual =
        Repo.insert!(struct(Backup, %{hd(rows) | id: Ket.ID.generate("bkp"), source: "manual"}))

      failed =
        Repo.insert!(%Backup{
          id: Ket.ID.generate("bkp"),
          plan_id: plan.id,
          org_id: c.org,
          scope: "org",
          source: "schedule",
          status: "failed",
          destination: %{"kind" => "staging"},
          started_at: ~U[2027-01-01 02:00:00.000000Z],
          created_by: "test"
        })

      assert Lifecycle.prune(plan) == []
      assert Repo.aggregate(from(b in Backup, where: b.status == "expired"), :count) == 0

      Repo.delete!(failed)
      expired = Lifecycle.prune(plan)
      assert length(expired) == 365 - 14

      kept =
        Repo.all(
          from(b in Backup,
            where: b.status == "ok" and b.source == "schedule",
            select: b.finished_at
          )
        )
        |> Enum.map(&Date.to_iso8601(DateTime.to_date(&1)))
        |> Enum.sort(:desc)

      assert kept == @kept
      assert Repo.get!(Backup, manual.id).status == "ok"
      assert Lifecycle.prune(plan) == []
    end
  end

  test "a backup that failed verification neither takes a retention slot nor expires", c do
    {:ok, plan} =
      Plans.create(
        %{kind: :org, org_id: c.org},
        %{
          "name" => "daily",
          "destination" => %{"kind" => "staging"},
          "encryption" => "none",
          "schedule" => "0 2 * * *",
          "retention" => %{"keep_last" => 1, "daily" => 0, "weekly" => 0, "monthly" => 0}
        },
        "test"
      )

    [old, good, corrupt] =
      for d <- 1..3 do
        at = DateTime.new!(Date.new!(2026, 12, d), ~T[02:00:00.000000], "Etc/UTC")

        Repo.insert!(%Backup{
          id: Ket.ID.generate("bkp"),
          plan_id: plan.id,
          org_id: c.org,
          scope: "org",
          source: "schedule",
          status: "ok",
          verify_status: if(d == 3, do: "failed"),
          destination: %{"kind" => "staging"},
          started_at: at,
          finished_at: at,
          created_by: "test"
        })
      end

    assert Lifecycle.prune(plan) == [old.id]
    assert Repo.get!(Backup, good.id).status == "ok"
    assert Repo.get!(Backup, corrupt.id).status == "ok"
  end

  describe "the minute tick" do
    test "seeds the default plan once and starts due plans once", c do
      assert %{runs: []} = Tick.tick(DateTime.utc_now())

      assert [
               %Plan{scope: "instance", enabled: false, destination: %{"kind" => "download"}} =
                 seeded
             ] = Repo.all(Plan)

      assert seeded.org_id == c.org and seeded.next_run_at == nil
      Tick.tick(DateTime.utc_now())
      assert [_] = Repo.all(Plan)

      {:ok, plan} =
        run(c, "backup_plans.create", %{
          "scope" => "org",
          "name" => "dl",
          "destination" => %{"kind" => "download"},
          "include" => %{"analytics" => "skip"},
          "encryption" => "none",
          "schedule" => "0 2 * * *",
          "download_ttl_h" => 2
        })

      {:ok, due, _} = DateTime.from_iso8601(plan.next_run_at)
      at = DateTime.add(due, 5)
      assert %{runs: [id]} = Tick.tick(at)
      assert %{runs: []} = Tick.tick(at)
      assert %Backup{source: "schedule", plan_id: pid} = Repo.get!(Backup, id)
      assert pid == plan.id

      assert :ok = Create.perform(%Oban.Job{args: job_args(id)})

      assert %Backup{status: "ok", destination: %{"kind" => "download", "expires_at" => exp}} =
               Repo.get!(Backup, id)

      {:ok, exp, _} = DateTime.from_iso8601(exp)
      assert Lifecycle.expire_downloads(DateTime.add(exp, 1)) == 1
      assert %Backup{status: "expired"} = Repo.get!(Backup, id)
      refute File.exists?(Path.join(c.staging, id <> ".ketbak"))
    end
  end

  describe "alert metrics" do
    setup c do
      :ok = AlertRules.seed(c.org)

      Repo.update_all(from(r in Rule, where: r.seeded and r.metric != "backup.age"),
        set: [enabled: false]
      )

      :ok
    end

    test "backup.age fires per plan past 26 h (the seeded rule)", c do
      {:ok, plan} =
        Plans.create(
          %{kind: :org, org_id: c.org},
          %{
            "name" => "nightly",
            "destination" => %{"kind" => "staging"},
            "encryption" => "none",
            "schedule" => "0 2 * * *"
          },
          "test"
        )

      now = DateTime.utc_now()

      Repo.insert!(%Backup{
        id: Ket.ID.generate("bkp"),
        plan_id: plan.id,
        org_id: c.org,
        scope: "org",
        source: "schedule",
        status: "ok",
        destination: %{"kind" => "staging"},
        started_at: DateTime.add(now, -30, :hour),
        finished_at: DateTime.add(now, -30, :hour),
        created_by: "test"
      })

      assert [%{name: "nightly", age_h: age}] = Lifecycle.ages(c.org, now)
      assert_in_delta age, 30.0, 0.01

      rule = Repo.one!(from(r in Rule, where: r.metric == "backup.age"))
      assert rule.enabled
      AlertRules.evaluate_rule(rule, now, nodes: @nodes)

      assert [%Incident{labels: %{"plan" => "nightly"}, value: v}] =
               Repo.all(from(i in Incident, where: i.rule_id == ^rule.id))

      assert_in_delta v, 30.0, 0.01
    end

    test "backup.failed opens an incident per plan; backup.succeeded resolves it", c do
      {:ok, r} =
        run(c, "alert_rules.create", %{
          "name" => "backup failed",
          "kind" => "event",
          "metric" => "backup.failed"
        })

      row = %Backup{id: "bkp_x", org_id: c.org, scope: "org", plan_id: nil, status: "failed"}
      plan = %Plan{name: "nightly"}

      for type <- ["backup.failed", "backup.succeeded"] do
        :ok = Lifecycle.emit(type, row, plan)
        [args] = events(type)
        _ = Dispatch.perform(%Oban.Job{args: args})

        if type == "backup.failed",
          do:
            assert(
              [%Incident{state: :firing, labels: %{"subject" => "nightly"}}] =
                Repo.all(from(i in Incident, where: i.rule_id == ^r.id))
            )
      end

      assert [%Incident{state: :resolved}] =
               Repo.all(from(i in Incident, where: i.rule_id == ^r.id))
    end
  end

  describe "Ops" do
    @ops ~w(backup_plans.list backup_plans.get backup_plans.create backup_plans.update backup_plans.delete
            backup_plans.run_now backup_plans.rescan backups.download backups.upload_url backups.verify backups.delete
            backups.inspect)

    test "every plan and file Op is in REST and MCP; sensitive inputs never reach MCP" do
      for name <- @ops do
        assert {:ok, op} = Ops.fetch(name)
        assert {method, "/api/v1/orgs/:org_id/" <> _} = op.http
        assert method in [:get, :post, :patch, :delete]
        assert {:ok, tool, _} = Catalog.fetch(name)
        refute Map.has_key?(tool["inputSchema"]["properties"] || %{}, "passphrase")
        assert String.length(op.description) <= 1200
      end

      assert {:ok, %{risk: :irreversible}} = Ops.fetch("backups.delete")
      assert {:ok, %{risk: :destructive}} = Ops.fetch("backup_plans.delete")

      conn =
        Plug.Test.conn(:get, "/api/v1/orgs/org_x/backup-plans")
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      assert conn.status == 401
    end

    test "instance scope and local destinations need instance admin", c do
      {:ok, p} = Tenancy.create_project(%{org_id: c.org, slug: "p", name: "P"})
      m = Repo.insert!(%Member{email: "pa@b.c"})
      Repo.insert!(%Membership{org_id: c.org, member_id: m.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: "project_admin"})
      admin = %Actor{kind: :member, id: m.id, org_id: c.org}

      base = %{
        "org_id" => c.org,
        "name" => "x",
        "destination" => %{"kind" => "staging"},
        "encryption" => "none"
      }

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("backup_plans.create", admin, Map.put(base, "scope", "instance"))

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run(
                 "backup_plans.create",
                 admin,
                 Map.merge(base, %{
                   "scope" => "project",
                   "project_id" => p.id,
                   "destination" => %{"kind" => "local", "path" => "/mnt/b"}
                 })
               )

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("backups.upload_url", admin, %{"org_id" => c.org})

      assert {:ok, %{scope: "project"}} =
               Ops.run(
                 "backup_plans.create",
                 admin,
                 Map.merge(base, %{"scope" => "project", "project_id" => p.id})
               )

      # a scheduled passphrase plan needs its passphrase
      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(
                 c,
                 "backup_plans.create",
                 Map.merge(base, %{
                   "scope" => "org",
                   "encryption" => "passphrase",
                   "schedule" => "0 2 * * *"
                 })
               )
    end
  end
end
