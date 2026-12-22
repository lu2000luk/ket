defmodule Ket.Cloudflare.LogpushJobsTest do
  # #582 (28 §12, §24): the cloudflare_logpush Ops, by hand and against Ket.Test.FakeCloudflare, which tests a job's
  # destination over HTTP with this node's real listener before it accepts it. Node-global app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Cloudflare.{Kind, LogpushJob, LogpushJobs, State, TokenCheck}
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCloudflare

  setup do
    fake = FakeCloudflare.start()

    {:ok, web} =
      Bandit.start_link(plug: KetWeb.PathDispatch, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(web)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    boot = Application.get_env(:ket, :boot, [])
    saved = Application.get_env(:ket, Ket.Cloudflare, [])
    url = "http://127.0.0.1:#{port}"
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, url))

    Application.put_env(
      :ket,
      Ket.Cloudflare,
      Keyword.merge(saved, api_url: fake.url, allow_hosts: ["127.0.0.1"])
    )

    on_exit(fn ->
      FakeCloudflare.stop(fake)
      if Process.alive?(web), do: Supervisor.stop(web)
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, Ket.Cloudflare, saved)
    end)

    token = "cfut_" <> Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    FakeCloudflare.put_token(fake, token)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "live", name: "L", kind: :custom})

    [owner, dev] =
      for {mail, role} <- [{"o@b.c", "owner"}, {"d@b.c", "member"}] do
        m = Repo.insert!(%Member{email: mail})
        Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
        %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}
      end

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    {:ok, check} = TokenCheck.run(token, [])

    {:ok, install, _} =
      Ket.Cloudflare.connect(%{org_id: org.id}, %{token: token, env_id: env.id}, check, "test")

    %{
      fake: fake,
      url: url,
      token: token,
      org: org.id,
      env: env.id,
      owner: owner,
      dev: dev,
      i: install
    }
  end

  defp run(c, op, input \\ %{}, actor \\ nil),
    do:
      Ops.run(
        "cloudflare_logpush." <> op,
        actor || c.owner,
        input |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("env_id", c.env)
      )

  defp run!(c, op, input) do
    {:ok, out} = run(c, op, input)
    out
  end

  defp jobs, do: Repo.all(LogpushJob)
  defp key(id), do: Repo.get!(Keys.Key, id)

  test "by hand: create shows the destination once; Cloudflare's upload to it verifies the job",
       c do
    out =
      run!(c, "create", %{
        dataset: "workers_trace_events",
        fields: ["EventTimestampMs", "ScriptName", "Logs"]
      })

    assert %{job: %{mode: "paste", scope: "account", name: "ket-live-workers_trace_events"} = job} =
             out

    assert out.destination_conf =~
             "#{c.url}/logpush/v1/workers_trace_events?header_Authorization=Bearer%20ket_sk_"

    assert out.request_body["destination_conf"] == out.destination_conf

    assert out.request_body["output_options"]["field_names"] == [
             "EventTimestampMs",
             "ScriptName",
             "Logs"
           ]

    assert out.curl =~ "accounts/$ACCOUNT_ID/logpush/jobs"
    assert key(job.key_id).binding == %{"kind" => "cloudflare_logpush", "id" => job.id}

    assert {200, _} = FakeCloudflare.send_logpush(out.destination_conf, :validate)
    assert %{verified_at: %DateTime{}} = got = run!(c, "get", %{id: job.id})
    secret = out.destination_conf |> String.split("Bearer%20") |> List.last()
    refute inspect({got, run!(c, "list", %{}), Repo.all(Entry)}) =~ secret
    assert FakeCloudflare.jobs(c.fake) == []

    # keys.rotate sends to the right Op
    assert {:error, %Error{message: m}} =
             Ops.run("keys.rotate", c.owner, %{"org_id" => c.org, "key_id" => job.key_id})

    assert m =~ "cloudflare_logpush.rotate_key"

    # rotation by hand: the new destination, both keys in the grace
    new = run!(c, "rotate_key", %{id: job.id})
    assert new.destination_conf != out.destination_conf and new.job.key_id != job.key_id

    for o <- [out, new],
        do: assert({200, _} = FakeCloudflare.send_logpush(o.destination_conf, :validate))

    assert %{name: "renamed"} =
             run!(c, "update", %{id: job.id, name: "renamed", edge_mode: "all"})

    assert %{id: id} = run!(c, "delete", %{id: job.id})
    assert id == job.id and jobs() == []
    assert {401, _} = FakeCloudflare.send_logpush(new.destination_conf, :validate)
    assert {:error, %Error{code: :not_found}} = run(c, "get", %{id: job.id})
  end

  test "input: datasets, scopes, fields, filters and the number of jobs", c do
    assert {:error, %Error{code: :invalid_input}} = run(c, "create", %{dataset: "nope"})

    assert {:error, %Error{message: "Cloudflare has nel_reports per zone" <> _}} =
             run(c, "create", %{dataset: "nel_reports", scope: "account"})

    assert {:error, %Error{code: :invalid_input} = e} =
             run(c, "create", %{dataset: "http_requests", fields: ["ClientIP"]})

    assert inspect(e) =~ "RayID"

    assert {:error, %Error{} = e} =
             run(c, "create", %{dataset: "nel_reports", fields: ["Timestamp", "Nope"]})

    assert inspect(e) =~ "Nope"

    long = %{
      "where" => %{"key" => "Type", "operator" => "eq", "value" => String.duplicate("x", 1000)}
    }

    assert {:error, %Error{}} = run(c, "create", %{dataset: "nel_reports", filter: long})

    # http_requests has a filter of its own; null turns it off
    assert %{job: %{filter: %{"where" => %{"or" => [_, _]}}}} =
             run!(c, "create", %{dataset: "http_requests"})

    assert %{job: %{filter: nil} = job, request_body: b} =
             run!(c, "create", %{dataset: "http_requests", filter: nil})

    refute Map.has_key?(b, "filter")
    filter = %{"where" => %{"key" => "EdgeResponseStatus", "operator" => "eq", "value" => 500}}
    assert %{filter: ^filter} = run!(c, "update", %{id: job.id, filter: filter})
    assert %{filter: nil} = run!(c, "update", %{id: job.id, filter: nil})
    assert %{jobs: [_, _], unmanaged: nil} = run!(c, "list", %{dataset: "http_requests"})
    assert %{jobs: [_], next: next} = run!(c, "list", %{limit: 1})
    assert %{jobs: [%{id: id}], next: nil} = run!(c, "list", %{limit: 1, after: next})
    assert id == job.id

    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :logpush_max_jobs, 2))

    assert {:error, %Error{code: :conflict, message: m}} =
             run(c, "create", %{dataset: "nel_reports"})

    assert m =~ "KET_LOGPUSH_MAX_JOBS"

    assert LogpushJobs.body(job, nil)["max_upload_interval_seconds"] == 30
    Application.put_env(:ket, :boot, Keyword.put(boot, :logpush_upload_interval_s, 120))
    assert LogpushJobs.body(job, nil)["max_upload_interval_seconds"] == 120
  end

  test "through the API: the job is created after Cloudflare's test upload, changed, rotated and deleted",
       c do
    out =
      run!(c, "create", %{
        dataset: "http_requests",
        integration: "cloudflare",
        scope_id: "example.com"
      })

    assert %{destination_conf: nil, curl: nil, request_body: nil} = out

    assert %{
             mode: "api",
             scope: "zone",
             scope_id: "zone-1",
             scope_name: "example.com",
             cloudflare_job_id: "146"
           } =
             job = out.job

    assert %{verified_at: %DateTime{}} = run!(c, "get", %{id: job.id})

    assert [%{"place" => "zones/zone-1", "filter" => f, "destination_conf" => conf} = remote] =
             FakeCloudflare.jobs(c.fake)

    assert Jason.decode!(f) == job.filter
    assert remote["output_options"]["timestamp_format"] == "unixnano"

    assert {200, _} =
             FakeCloudflare.send_logpush(conf, [
               %{RayID: "8f3a1c2d4e5f6071", EdgeStartTimestamp: 1, EdgeResponseStatus: 500}
             ])

    # only Cloudflare's own settings are sent there
    n = length(FakeCloudflare.calls(c.fake))
    run!(c, "update", %{id: job.id, edge_mode: "all"})
    assert length(FakeCloudflare.calls(c.fake)) == n

    assert %{enabled: false, filter: nil} =
             run!(c, "update", %{id: job.id, enabled: false, filter: nil})

    assert [%{"enabled" => false, "filter" => "", "destination_conf" => ^conf}] =
             FakeCloudflare.jobs(c.fake)

    # the request id of Cloudflare is in the audit log, the key is not
    entries = Repo.all(Entry)
    assert inspect(entries) =~ "8f3a1c2d4e5f"
    refute inspect(entries) =~ "ket_sk_"

    assert %{destination_conf: nil, job: %{key_id: k2}} =
             run!(c, "rotate_key", %{id: job.id, grace_s: 0})

    assert k2 != job.key_id
    [%{"destination_conf" => conf2}] = FakeCloudflare.jobs(c.fake)
    assert {200, _} = FakeCloudflare.send_logpush(conf2, :validate)
    assert {401, _} = FakeCloudflare.send_logpush(conf, :validate)

    # Cloudflare refuses: nothing changes here
    FakeCloudflare.break(c.fake, ~r/logpush/)
    assert {:error, %Error{}} = run(c, "update", %{id: job.id, name: "x"})
    assert {:error, %Error{}} = run(c, "rotate_key", %{id: job.id})
    assert {:error, %Error{}} = run(c, "delete", %{id: job.id})
    assert %{key_id: ^k2, name: "ket-live-http_requests"} = run!(c, "get", %{id: job.id})
    assert {200, _} = FakeCloudflare.send_logpush(conf2, :validate)
    FakeCloudflare.break(c.fake, nil)

    run!(c, "delete", %{id: job.id})
    assert FakeCloudflare.jobs(c.fake) == [] and jobs() == []
    assert {401, _} = FakeCloudflare.send_logpush(conf2, :validate)
  end

  test "a refused create leaves no job and no key, and names what is missing", c do
    FakeCloudflare.put_token(c.fake, c.token, can: [:accounts, :zones])
    input = %{dataset: "workers_trace_events", integration: "cloudflare"}
    assert {:error, %Error{code: :forbidden, message: m}} = run(c, "create", input)
    assert m =~ "Logs"
    assert jobs() == []

    # Ket refuses the test upload
    FakeCloudflare.put_token(c.fake, c.token)
    IngestWALMemory.set_pressure(true)
    assert {:error, %Error{message: m}} = run(c, "create", input)
    refute m =~ "ket_sk_"
    assert jobs() == [] and FakeCloudflare.jobs(c.fake) == []
    live = for k <- Repo.all(Keys.Key), k.binding != nil, k.revoked_at == nil, do: k
    assert live == []
    IngestWALMemory.set_pressure(false)

    assert {:error, %Error{message: m}} =
             run(c, "create", %{
               dataset: "nel_reports",
               integration: "cloudflare",
               scope_id: "other.com"
             })

    assert m =~ "no zone \"other.com\""

    assert {:error, %Error{details: %{reason: "zone_required"}}} =
             run(c, "create", %{dataset: "nel_reports", integration: "cloudflare"})
  end

  test "an ownership challenge is answered from the file Cloudflare wrote", c do
    FakeCloudflare.ownership(c.fake, "eyJhbGciOiJkaXIifQ..owner-token-1")
    out = run!(c, "create", %{dataset: "workers_trace_events", integration: "cloudflare"})
    assert [%{"id" => id}] = FakeCloudflare.jobs(c.fake)
    assert out.job.cloudflare_job_id == to_string(id)
  end

  test "unmanaged jobs are listed, adopted with a key of their own, and not twice", c do
    conf =
      c.url <> "/logpush/v1/firewall_events?header_Authorization=Bearer%20ket_sk_oldkeyoldkey"

    id =
      FakeCloudflare.put_job(c.fake, "zones/zone-1", %{
        "name" => "waf",
        "dataset" => "firewall_events",
        "destination_conf" => conf,
        "filter" => ~s({"where":{"key":"Action","operator":"eq","value":"block"}}),
        "output_options" => %{
          "output_type" => "ndjson",
          "field_names" => ["RayID", "Action", "SomethingNew"],
          "sample_rate" => 0.5
        }
      })

    FakeCloudflare.put_job(c.fake, "accounts/acc-1", %{
      "name" => "elsewhere",
      "dataset" => "audit_logs_v2",
      "destination_conf" => "https://logs.example.org/logpush/v1/audit_logs_v2"
    })

    assert %{jobs: [], unmanaged: [row], unmanaged_truncated: false} =
             run!(c, "list", %{integration: "cloudflare"})

    assert %{
             cloudflare_job_id: jid,
             name: "waf",
             scope: "zone",
             scope_name: "example.com",
             supported: true
           } = row

    assert row.destination == c.url <> "/logpush/v1/firewall_events"

    input = %{
      integration: "cloudflare",
      scope: "zone",
      scope_id: "zone-1",
      cloudflare_job_id: jid
    }

    job = run!(c, "adopt", input)
    assert %{mode: "api", name: "waf", sample_rate: 0.5, enabled: true} = job

    assert "Datetime" in job.fields and "Action" in job.fields and
             "SomethingNew" not in job.fields

    assert job.filter == %{
             "where" => %{"key" => "Action", "operator" => "eq", "value" => "block"}
           }

    assert %{"destination_conf" => new} =
             Enum.find(FakeCloudflare.jobs(c.fake), &(&1["id"] == id))

    refute new =~ "oldkeyoldkey"
    assert {200, _} = FakeCloudflare.send_logpush(new, :validate)

    assert %{jobs: [%{id: jid2}], unmanaged: []} = run!(c, "list", %{integration: "cloudflare"})
    assert jid2 == job.id
    assert {:error, %Error{code: :conflict}} = run(c, "adopt", input)

    assert {:error, %Error{details: %{reason: "elsewhere"}}} =
             run(c, "adopt", %{
               integration: "cloudflare",
               scope: "account",
               scope_id: "acc-1",
               cloudflare_job_id: to_string(id + 1)
             })

    assert length(jobs()) == 1
  end

  test "who may: keys:write to issue, integrations:admin for a connection; a gone one needs ket_only",
       c do
    assert %{job: job} =
             run!(c, "create", %{dataset: "workers_trace_events", integration: "cloudflare"})

    refute match?({:ok, _}, run(c, "update", %{id: job.id, name: "x"}, c.dev))

    refute match?(
             {:ok, _},
             run(c, "create", %{dataset: "nel_reports", integration: "cloudflare"}, c.dev)
           )

    # inside a transaction Cloudflare could not be taken back
    assert {:error, %Error{details: %{reason: "not_in_transaction"}}} =
             Repo.transact_write(fn -> run(c, "delete", %{id: job.id}) end)

    Repo.delete!(Repo.get!(Integrations.Integration, c.i.id))
    State.changed(job.id)
    assert {:error, %Error{details: %{reason: "no_connection"}}} = run(c, "delete", %{id: job.id})
    assert %{} = run!(c, "delete", %{id: job.id, ket_only: true})
    assert [_] = FakeCloudflare.jobs(c.fake)
  end

  test "the health check reads what Cloudflare says of the jobs; status lists them", c do
    %{job: job} = run!(c, "create", %{dataset: "workers_trace_events", integration: "cloudflare"})
    {:ok, inst} = Integrations.resolved(Repo.get!(Integrations.Integration, c.i.id), nil)
    assert :ok = Kind.health(inst, [])

    FakeCloudflare.change_job(c.fake, 146, %{
      "last_complete" => "2026-11-01T00:00:00Z",
      "last_error" => "2026-11-01T00:05:00Z",
      "error_message" => "401 from ket_sk_abcdefghijkl"
    })

    assert {:degraded, m} = Kind.health(inst, [])
    assert m =~ job.name

    assert {:ok, %{logpush_jobs: [%{id: id, cloudflare: cf}]}} =
             Ops.run("cloudflare.status", c.owner, %{"org_id" => c.org, "id" => "cloudflare"})

    assert id == job.id
    assert %{error: "401 from [key]", last_error: ~U[2026-11-01 00:05:00.000000Z]} = cf
  end

  test "guide: a new job's values or an existing job, never a key", c do
    guide = run!(c, "guide", %{dataset: "http_requests", scope_id: "z9"})
    assert %{id: nil, scope: "zone", scopes: ["zone", "account"]} = guide
    assert guide.destination_conf =~ "Bearer%20ket_sk_..."
    assert guide.curl =~ "zones/z9/logpush/jobs" and guide.job["filter"] =~ "CacheCacheStatus"
    assert "RayID" in guide.required_fields and "RayID" in guide.fields
    # Cloudflare cannot reach a loopback address
    assert Enum.any?(guide.notes, &(&1 =~ "KET_PUBLIC_URL"))
    assert jobs() == []

    %{job: job, destination_conf: conf} = run!(c, "create", %{dataset: "nel_reports"})
    guide = run!(c, "guide", %{id: job.id})
    assert %{dataset: "nel_reports", id: id} = guide
    assert id == job.id
    refute inspect(guide) =~ conf |> String.split("Bearer%20") |> List.last()
    assert {:error, %Error{details: %{reason: "dataset_or_id"}}} = run(c, "guide")
  end

  test "over HTTP the guide is not taken for a job id", c do
    {:ok, key, _} =
      Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "k", surfaces: ["rest"]})

    url = c.url <> "/api/v1/environments/#{c.env}/cloudflare/logpush/guide?dataset=nel_reports"

    {:ok, r} =
      Ket.Egress.request("GET", url, [{"authorization", "Bearer " <> key}], "",
        allow_hosts: ["127.0.0.1"]
      )

    assert {r.status, Jason.decode!(r.body)["dataset"]} == {200, "nel_reports"}
  end
end
