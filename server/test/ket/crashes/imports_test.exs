defmodule Ket.Crashes.ImportsTest do
  # #246 (12 §10.2): Sentry and GlitchTip crash import against `Ket.Test.FakeSentry` (recorded API responses and
  # webhooks): history through the import run, the crash pipeline's grouping into one Ket issue per source issue,
  # users and `$crash` events, state both ways with the echo ignored, signed webhooks, GlitchTip's malformed Link
  # header, dedupe and forwarding out. The in-memory WAL, the issue writer and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Crashes.{Imports, Issue, IssueWriter, Pipeline}
  alias Ket.Crashes.Jobs.{ImportState, ImportWriteBack}
  alias Ket.{IngestWALMemory, Ops}
  alias Ket.Integrations.Jobs.{Receive, Run}
  alias Ket.Test.{ConnectorsFixture, FakeSentry}
  alias KetWeb.PathDispatch

  @client_secret "sentry-client-secret-0123456789abcdef"

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    Application.put_env(:ket, Imports, allow_hosts: ["127.0.0.1"], page: 2)
    IngestWALMemory.reset()
    :ets.delete_all_objects(:ket_ingest_dedup)
    IssueWriter.flush()
    fake = FakeSentry.start()

    on_exit(fn ->
      Application.delete_env(:ket, Imports)
      FakeSentry.stop(fake)
    end)

    Map.put(c, :fake, fake)
  end

  defp scope(c), do: %{org_id: c.org, project_id: c.project, env_id: c.env}

  defp install!(c, kind, extra \\ %{}) do
    input =
      Map.merge(scope(c), %{
        kind: kind,
        name: kind,
        config:
          Map.merge(
            %{"base_url" => c.fake.url, "organization" => "acme", "write_back" => true},
            extra
          ),
        credentials: %{"token" => "tok", "dsn" => "http://pubkey@127.0.0.1:#{c.fake.port}/42"}
      })

    {:ok, created} = Ops.run("integrations.create", c.admin, input)

    # Sentry signs with the integration's client secret: the owner pastes it in as the inbound secret
    secret = %{id: created.id, secret: @client_secret}

    if kind == "sentry",
      do:
        {:ok, _} =
          Ops.run("integrations.rotate_inbound_secret", c.admin, Map.merge(scope(c), secret))

    created
  end

  defp run_import!(c, created, op, extra \\ %{}) do
    {:ok, _} = Ops.run(op, c.admin, Map.merge(scope(c), Map.put(extra, :id, created.id)))
    [job] = all_enqueued(worker: Run)
    :ok = perform_job(Run, job.args)
    Ket.Repo.delete_all(from(j in Oban.Job, where: j.worker == "Ket.Integrations.Jobs.Run"))

    {:ok, %{runs: [run | _]}} =
      Ops.run("integration_runs.list", c.admin, Map.put(scope(c), :id, created.id))

    run
  end

  defp crashes do
    for {_env, entries} <- IngestWALMemory.appended(), {:crash_raw, rec} <- entries, do: rec
  end

  defp payload(rec),
    do: rec.payload |> :zstd.decompress() |> IO.iodata_to_binary() |> Jason.decode!()

  # the edge batcher's prepare step and the issue writer, as in production
  defp pipeline!(c, recs \\ crashes()) do
    Pipeline.prepare(c.env, for(rec <- recs, do: {:crash_raw, rec}))
    IssueWriter.flush()
  end

  defp state_jobs!,
    do: for(j <- all_enqueued(worker: ImportState), do: perform_job(ImportState, j.args))

  defp inst(created, c), do: %{id: created.id, kind: created.kind, env_id: c.env}

  test "history: recorded Sentry issues become Ket issues and occurrences linked to users", c do
    created = install!(c, "sentry")
    run = run_import!(c, created, "integrations.backfill", %{from: ~U[2026-11-01 00:00:00Z]})

    assert run.status == "ok"
    assert %{"issues" => 2, "events" => 4, "imported" => 4} = run.stats
    # issues paged by the Link cursor (page size 2), events of 1001 over two pages, full bodies
    log = FakeSentry.log(c.fake)

    assert Enum.any?(
             log,
             &match?(
               {"GET", "/api/0/organizations/acme/issues/1001/events/",
                %{"full" => "true", "cursor" => _}},
               &1
             )
           )

    events = Enum.map(crashes(), &payload/1)
    assert length(events) == 4
    top = Enum.find(events, &(&1["event_id"] == "a1b2c3d4-e5f6-4788-90ab-cdef00000003"))
    assert top["fingerprint"] == ["$import", created.id, "1001"]
    assert top["user"]["app_user_id"] == "u_42"
    refute inspect(top) =~ "ada@example.com"
    assert top["release"] == "shop-web@2.4.1"
    assert top["tags"]["imported_from"] == "sentry"

    assert [%{"type" => "TypeError", "stacktrace" => %{"frames" => [_, frame]}}] =
             top["exception"]

    assert %{"lineno" => 41, "in_app" => true, "function" => "computeTotal"} = frame
    assert Enum.all?(crashes(), &(&1[:import] == true))

    # the pipeline groups by the source issue: two Ket issues, `$crash` events for the users
    recs = crashes()
    IngestWALMemory.reset()
    pipeline!(c, recs)
    i1 = Imports.issue_id(c.env, inst(created, c), "1001")
    i2 = Imports.issue_id(c.env, inst(created, c), "1002")
    assert %Issue{status: "unresolved"} = Ket.Repo.get(Issue, i1)
    assert %Issue{} = Ket.Repo.get(Issue, i2)
    assert inspect(IngestWALMemory.appended()) =~ "$crash"

    # state: links and the source status (1002 is resolved in Sentry); integration changes are not written back
    state_jobs!()
    assert %Issue{status: "resolved", links: [link]} = Ket.Repo.get(Issue, i2)

    assert %{
             "provider" => "sentry",
             "external_id" => "1002",
             "url" => "https://sentry.example/" <> _
           } = link

    assert all_enqueued(worker: ImportWriteBack) == []

    # a second backfill dedupes every event
    IngestWALMemory.reset()
    Ket.Repo.delete_all(Oban.Job)
    run = run_import!(c, created, "integrations.backfill", %{from: ~U[2026-11-01 00:00:00Z]})
    assert %{"imported" => 0, "deduped" => 4} = run.stats
  end

  test "Ket → Sentry write-back, and the incoming echo is ignored", c do
    created = install!(c, "sentry")
    run_import!(c, created, "integrations.backfill", %{from: ~U[2026-11-01 00:00:00Z]})
    pipeline!(c)
    state_jobs!()
    Ket.Repo.delete_all(Oban.Job)
    i1 = Imports.issue_id(c.env, inst(created, c), "1001")

    {:ok, _} = Ops.run("issues.update", c.admin, %{env_id: c.env, id: i1, status: "resolved"})
    assert [job] = all_enqueued(worker: ImportWriteBack)
    assert :ok = perform_job(ImportWriteBack, job.args)

    assert [{"/api/0/organizations/acme/issues/1001/", %{"status" => "resolved"}}] =
             FakeSentry.puts(c.fake)

    # Sentry's webhook for that change: same status, no new write-back
    Ket.Repo.delete_all(Oban.Job)

    body =
      File.read!(Path.expand("../../fixtures/sentry_api/webhook_issue_resolved.json", __DIR__))

    assert post_hook(created, body, "issue", sign(body)).status == 202
    [r] = all_enqueued(worker: Receive)
    assert :ok = perform_job(Receive, r.args)
    state_jobs!()
    assert all_enqueued(worker: ImportWriteBack) == []
    assert length(FakeSentry.puts(c.fake)) == 1
  end

  test "Sentry webhooks: signature checked, error.created and event_alert carry events", c do
    created = install!(c, "sentry")
    dir = Path.expand("../../fixtures/sentry_api", __DIR__)

    for {file, resource} <- [
          {"webhook_error_created.json", "error"},
          {"webhook_event_alert.json", "event_alert"}
        ] do
      body = File.read!(Path.join(dir, file))
      assert post_hook(created, body, resource, "bad" <> String.duplicate("0", 61)).status == 401
      assert post_hook(created, body, resource, sign(body)).status == 202
    end

    for j <- all_enqueued(worker: Receive), do: assert(:ok = perform_job(Receive, j.args))

    ids = crashes() |> Enum.map(&payload/1) |> Map.new(&{&1["event_id"], &1})

    assert %{"fingerprint" => ["$import", _, "1003"], "user" => %{"app_user_id" => "u_42"}} =
             ids["d4d4d4d4-e5e5-4f5f-8a6a-707082828282"]

    assert %{"level" => "fatal", "fingerprint" => ["$import", _, "1004"]} =
             ids["e5e5e5e5-f6f6-4a6a-8b7b-808093939393"]

    assert length(all_enqueued(worker: ImportState)) == 2
  end

  test "GlitchTip: malformed Link headers page by time, bodies from the JSON view, alerts poll",
       c do
    gt = FakeSentry.fixture("glitchtip_event.json")

    issues =
      for {id, seen} <- [
            {"7", "2026-12-08T09:15:00Z"},
            {"6", "2026-12-07T09:00:00Z"},
            {"5", "2026-12-06T09:00:00Z"}
          ],
          do: %{"id" => id, "status" => "unresolved", "lastSeen" => seen}

    FakeSentry.put(c.fake, :issues, issues)
    FakeSentry.put(c.fake, :link, :malformed)

    FakeSentry.put(c.fake, :events, %{
      "7" => [%{"id" => gt["event_id"], "dateCreated" => gt["timestamp"]}]
    })

    FakeSentry.put(c.fake, :json, %{gt["event_id"] => gt})
    created = install!(c, "glitchtip")
    run = run_import!(c, created, "integrations.backfill", %{from: ~U[2026-11-01 00:00:00Z]})

    assert %{"issues" => 3, "imported" => 1, "pages" => 2} = run.stats

    ends =
      for {"GET", "/api/0/organizations/acme/issues/", q} <- FakeSentry.log(c.fake), do: q["end"]

    assert List.last(ends) =~ "2026-12-07T09:00:00"

    assert [
             %{
               "tags" => %{"queue" => "emails", "imported_from" => "glitchtip"},
               "release" => "worker@3.1.0"
             }
           ] =
             Enum.map(crashes(), &payload/1)

    # an alert webhook (no signature, no event) starts a poll
    assert post_hook(created, ~s({"text":"GlitchTip Alert"}), nil, nil).status == 202
    [r] = all_enqueued(worker: Receive)
    assert :ok = perform_job(Receive, r.args)
    assert [_] = all_enqueued(worker: Run)
  end

  test "the poll continues from its cursor and forwarding sends an envelope to the DSN", c do
    created = install!(c, "sentry")
    run = run_import!(c, created, "integrations.sync_now")
    assert run.status == "ok"
    assert %{"since" => _} = Ket.Repo.get(Ket.Integrations.Integration, created.id).cursor

    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    msg = %{
      title: "SHOP-1 TypeError",
      text: "x",
      severity: "error",
      url: nil,
      data: %{},
      action: :trigger
    }

    assert :ok = Ket.Integrations.deliver(target, "sentry", msg)
    assert [{"/api/42/envelope/", auth, body}] = FakeSentry.envelopes(c.fake)
    assert auth =~ "sentry_key=pubkey"
    [_header, ~s({"type":"event"}), event] = String.split(body, "\n")

    assert %{"message" => "SHOP-1 TypeError", "tags" => %{"forwarded_from" => "ket"}} =
             Jason.decode!(event)

    assert :ok = Ket.Integrations.deliver(target, "sentry", %{msg | action: :resolve})
    assert length(FakeSentry.envelopes(c.fake)) == 1
  end

  test "Link header parsing" do
    ok =
      ~s(<https://sentry.io/api/0/x/?&cursor=0:0:1>; rel="previous"; results="false"; cursor="0:0:1", ) <>
        ~s(<https://sentry.io/api/0/x/?&cursor=0:100:0>; rel="next"; results="true"; cursor="0:100:0")

    assert Imports.parse_link(ok) == {:ok, "0:100:0"}

    assert Imports.parse_link(String.replace(ok, ~s(results="true"), ~s(results="false"))) ==
             {:ok, nil}

    assert Imports.parse_link(nil) == {:ok, nil}
    assert Imports.parse_link(~s(<https://x>; rel=next; results=true)) == :error

    assert {:ok, "https://h:9000/sentry/api/42/envelope/", _} =
             Imports.dsn("https://k@h:9000/sentry/42")

    assert {:error, _} = Imports.dsn("not a dsn")
  end

  defp sign(body),
    do: Base.encode16(:crypto.mac(:hmac, :sha256, @client_secret, body), case: :lower)

  defp post_hook(created, body, resource, sig) do
    [_, path] = String.split(created.inbound.url, "/i/v1/hooks/", parts: 2)

    conn(:post, "/i/v1/hooks/" <> path, body)
    |> put_req_header("content-type", "application/json")
    |> then(&if(resource, do: put_req_header(&1, "sentry-hook-resource", resource), else: &1))
    |> then(&if(sig, do: put_req_header(&1, "sentry-hook-signature", sig), else: &1))
    |> put_req_header("sentry-hook-timestamp", Integer.to_string(System.os_time(:second)))
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp perform_job(worker, args),
    do: Oban.Testing.perform_job(worker, args, repo: Ket.Repo.impl())

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Ket.Repo.impl()] ++ opts)
end
