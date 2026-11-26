defmodule Ket.Crashes.PipelineTest do
  # The crash pipeline end to end against the dev ClickHouse: router → the disk WAL → the crash_occurrences
  # batcher with the pipeline's prepare step (grouping) → ClickHouse, the issue writer → issues; session items →
  # release_sessions → release_health.get; issue stats, the occurrence issue filter, the grouping-rule preview and
  # the until_count ignore sweep. The WAL log and the issue writer are named singletons: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Analytics.CH.Migrator
  alias Ket.Crashes.{Grouping, Issue, IssueWriter, Pipeline, Release, Spool}
  alias Ket.Crashes.Grouping.Rules
  alias Ket.Crashes.Jobs.IgnoreConditions
  alias Ket.Ingest.{Batcher, RateLimit}
  alias Ket.Ingest.WAL.{Disk, Log}
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @fixtures Path.expand("../../fixtures/sentry", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :e87_ch

  setup_all do
    db = "e87_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, c} = Ch.start_link(@conn)

    Migrator.run(c,
      database: db,
      path: @path,
      canon_fn: "ket_canon_#{db}",
      dict_user: "ket",
      dict_password: "ket"
    )

    GenServer.stop(c)
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      {:ok, c} = Ch.start_link(@conn)
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
    end)

    %{db: db}
  end

  setup %{db: db, tmp_dir: dir} do
    start_supervised!(
      {Ch,
       @conn ++ [name: @pool, database: db, settings: [async_insert: 0, wait_end_of_query: 1]]}
    )

    start_supervised!({Log, dir: dir, disk_free: fn _ -> nil end})

    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.merge(old, wal: Disk, wal_dir: dir))
    Spool.reset()
    :ets.delete_all_objects(:ket_ingest_dedup)
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old)
      Spool.reset()
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    # the edge role's writer (flush_ms: :infinity in tests); drop what earlier tests left
    IssueWriter.flush()

    %{
      pk: pk,
      env: env,
      db: db,
      env_uuid: Ecto.UUID.cast!(elem(Ket.ID.decode(env.id, "env"), 1)),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp post_fixture(name, pk) do
    meta = @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
    q = meta["query"] |> Map.put("sentry_key", pk) |> URI.encode_query()

    conn(:post, meta["path"] <> "?" <> q, File.read!(Path.join(@fixtures, name <> ".body")))
    |> then(fn c ->
      case meta["headers"]["content-encoding"] do
        nil -> c
        enc -> put_req_header(c, "content-encoding", enc)
      end
    end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp post_crash(pk, id, lineno) do
    crash =
      Jason.encode!(%{
        "event_id" => id,
        "timestamp" => System.os_time(:millisecond),
        "platform" => "javascript",
        "level" => "error",
        "release" => "shop@2.0.0",
        "exception" => [
          %{
            "type" => "TypeError",
            "value" => "x is undefined",
            "stacktrace" => %{
              "frames" => [
                %{
                  "abs_path" => "https://s.io/a-1f2e3d4c.js",
                  "function" => "f",
                  "lineno" => lineno,
                  "in_app" => true
                }
              ]
            }
          }
        ],
        "user" => %{"app_user_id" => "u_#{lineno}"}
      })

    body = Enum.join(["{}", ~s({"type":"ket.crash","length":#{byte_size(crash)}}), crash], "\n")

    conn(:post, "/i/v1/envelope", body)
    |> put_req_header("authorization", "Bearer " <> pk)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp head do
    {:ok, head} = Log.subscribe(self())
    head
  end

  defp caught_up(name, n \\ 200) do
    cond do
      Log.checkpoints()[name] == head() -> :ok
      n == 0 -> flunk("#{name} did not catch up")
      # a background insert: poll (bounded) instead of sleeping for a fixed time
      true -> Process.sleep(25) && caught_up(name, n - 1)
    end
  end

  defp q(sql), do: Ch.query!(@pool, sql).rows

  defp op(c, name, params),
    do: Ops.run(name, c.owner, Map.put(params, "env_id", c.env.id), conn: @pool)

  test "crashes are grouped into issues; stats, filters, preview and the ignore sweep read ClickHouse",
       c do
    for name <- ["node-exception", "python-exception"],
        do: assert(post_fixture(name, c.pk).status == 200)

    # the same stack on another line: one issue
    assert post_crash(c.pk, "0193f1c2-0000-7000-8000-00000000000a", 10).status == 200
    assert post_crash(c.pk, "0193f1c2-0000-7000-8000-00000000000b", 99).status == 200

    start_supervised!(
      {Batcher,
       table: :crash_occurrences,
       log: Log,
       conn: @pool,
       flush_ms: 20,
       prepare: &Pipeline.prepare/2}
    )

    caught_up(:ch_crash_occurrences)
    assert %{created: created} = IssueWriter.flush()
    assert length(created) == 3

    rows =
      q("""
      SELECT toString(issue_id), hex(fingerprint), priority, JSONExtractString(payload, 'issue_id'),
             JSONExtractString(payload, 'grouping', 'fingerprint'), platform
      FROM crash_occurrences WHERE env_id = '#{c.env_uuid}' ORDER BY platform, uuid
      """)

    assert length(rows) == 4

    for [uuid, fp_hex, priority, iss, fp, _] <- rows do
      assert iss == Ket.ID.encode("iss", Ecto.UUID.dump!(uuid))
      assert iss == Ket.ID.derive_issue(c.env.id, Base.decode16!(fp_hex))
      assert String.downcase(fp_hex) == fp
      assert priority in 1..4
      assert iss in created
    end

    js = for [_, _, _, iss, _, "javascript"] <- rows, uniq: true, do: iss
    assert [js_issue] = js

    i = Repo.get!(Issue, js_issue)

    assert i.times_seen == 2 and i.title == "TypeError: x is undefined" and
             i.last_release == "shop@2.0.0"

    assert Repo.get_by(Release, version: "shop@2.0.0")

    # the $crash slim events went through the ingest path
    {:ok, records, :eof} = Log.read_range(:start, :end, 1000)

    crash_events =
      for {_, _, entries} <- records,
          {ev, _} <- entries,
          is_tuple(ev),
          elem(ev, 0) == "$crash",
          do: ev

    assert length(crash_events) >= 3

    assert {:ok, %{stats: %{occurrences: 2, users: 2, latest_id: latest}, short_id: "SHOP-" <> _}} =
             op(c, "issues.get", %{"id" => js_issue})

    assert latest in [
             "0193f1c2-0000-7000-8000-00000000000a",
             "0193f1c2-0000-7000-8000-00000000000b"
           ]

    assert {:ok, %{occurrences: [_, _]}} = op(c, "crashes.list", %{"issue_id" => js_issue})

    assert {:ok, %{issues: [%{id: ^js_issue}]}} =
             op(c, "issues.list", %{"release" => "shop@2.0.0"})

    # one rule that puts everything in one group: every sampled issue would move
    rules = [%{"match" => %{"function_glob" => "*"}, "fingerprint" => ["everything"]}]

    assert {:ok, %{preview: %{sampled: 3, would_regroup: 3, new_groups: 1}}} =
             op(c, "grouping_rules.update", %{"fingerprint_rules" => rules, "dry_run" => true})

    stored = Rules.stored(Tenancy.get_environment(c.env.id).settings)
    assert stored["fingerprint_rules"] == []

    # ignore until 2 occurrences in the last hour: met
    assert {:ok, %{status: "ignored"}} =
             op(c, "issues.update", %{
               "id" => js_issue,
               "ignore" => %{"mode" => "until_count", "count" => 2, "window_s" => 3600}
             })

    assert IgnoreConditions.run(DateTime.utc_now(), conn: @pool, database: c.db) == [js_issue]
    assert Repo.get!(Issue, js_issue).status == "unresolved"
    assert Base.encode16(Grouping.overflow(), case: :lower) != i.fingerprint
  end

  test "session items feed release health", c do
    for name <- ["node-session", "node-sessions"],
        do: assert(post_fixture(name, c.pk).status == 200)

    start_supervised!({Batcher, table: :release_sessions, log: Log, conn: @pool, flush_ms: 20})
    caught_up(:ch_release_sessions)

    assert [["app@1.2.3", 3]] =
             q(
               "SELECT release, toUInt64(count()) FROM release_sessions WHERE env_id = '#{c.env_uuid}' GROUP BY release"
             )

    for exact <- [false, true] do
      assert {:ok, %{approximate: approx, releases: [r]}} =
               op(
                 c,
                 "release_health.get",
                 %{
                   "exact" => exact,
                   "from" => "2026-11-01",
                   "to" => Date.to_iso8601(Date.utc_today())
                 }
                 |> drop_range(exact)
               )

      assert approx == not exact
      assert %{release: "app@1.2.3", sessions: 3, errored_sessions: 1, crashed_sessions: 0} = r
      assert r.crash_free_sessions == 1.0
    end

    IssueWriter.flush()
    assert Repo.get_by(Release, version: "app@1.2.3")
  end

  # exact reads are limited to 7 days: use the default range
  defp drop_range(params, true), do: Map.drop(params, ["from", "to"])
  defp drop_range(params, false), do: params
end
