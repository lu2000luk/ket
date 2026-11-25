defmodule Ket.Migrate.AppDBTest do
  # Real sqlite ↔ postgres copies: fresh SQLite files and randomly named Postgres databases on the dev deps.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ket.Boot.Heartbeat
  alias Ket.Migrate.AppDB
  alias Ket.Migrate.AppDB.{Conn, Copy, Values}

  @moduletag :tmp_dir
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  defp hex, do: Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  defp url("sqlite", dir), do: "file:" <> Path.join(dir, "#{hex()}.db")

  defp url("postgres", _dir) do
    url = "postgres://ket:ket@#{@host}:15432/ket_mig_#{hex()}"

    on_exit(fn ->
      {repo, opts} = Ket.Repo.config(url)
      repo.__adapter__().storage_down(opts)
    end)

    url
  end

  defp fresh(kind, url) do
    {:ok, conn} = Conn.open(kind, url, create: true)
    :ok = Conn.migrate(conn)
    conn
  end

  # a row given as {column, Postgres class, Postgres value}; written in the side's own form
  defp put(conn, table, row) do
    cols = Enum.map_join(row, ", ", &Conn.quote_id(elem(&1, 0)))
    ps = Enum.map_join(1..length(row), ", ", &Conn.ph(conn, &1))

    params =
      for {_, class, v} <- row,
          do: if(conn.dialect == :sqlite, do: Values.convert(v, class, :sqlite), else: v)

    Conn.query!(conn, "INSERT INTO #{table} (#{cols}) VALUES (#{ps})", params)
  end

  @ts ~N[2026-11-25 10:00:00.123456]
  @low <<0::128>>
  @high <<255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 254>>

  # 12 orgs (batches of 4), a project, two environments where the lower id links to the higher one (FK order inside
  # a self-referencing table), a member with a non-UTF-8 secret, a membership (composite key), four Oban jobs
  defp fixture(conn) do
    orgs =
      for i <- 1..12 do
        id = Ecto.UUID.bingenerate()
        settings = %{"n" => i, "tags" => ["a", "b"], "deep" => %{"x" => nil}}
        stamps = [{"inserted_at", :timestamp, @ts}, {"updated_at", :timestamp, @ts}]

        put(
          conn,
          "orgs",
          [
            {"id", :uuid, id},
            {"slug", :text, "org-#{i}"},
            {"name", :text, "Org ü #{i}"},
            {"settings", :json, settings}
          ] ++
            stamps
        )

        id
      end

    project = Ecto.UUID.bingenerate()
    stamps = [{"inserted_at", :timestamp, @ts}, {"updated_at", :timestamp, @ts}]

    put(
      conn,
      "projects",
      [
        {"id", :uuid, project},
        {"org_id", :uuid, hd(orgs)},
        {"slug", :text, "p"},
        {"name", :text, "P"}
      ] ++ stamps
    )

    env = fn id, link ->
      put(
        conn,
        "environments",
        [
          {"id", :uuid, id},
          {"project_id", :uuid, project},
          {"slug", :text, "e#{:binary.first(id)}"},
          {"name", :text, "E"},
          {"kind", :text, "production"},
          {"identity_link_env_id", :uuid, link}
        ] ++ stamps
      )
    end

    env.(@high, nil)
    env.(@low, @high)

    member = Ecto.UUID.bingenerate()

    put(
      conn,
      "members",
      [
        {"id", :uuid, member},
        {"email", :text, "a@example.com"},
        {"totp_secret", :bytea, <<0, 1, 2, 255, 128>>}
      ] ++
        stamps
    )

    put(conn, "memberships", [
      {"org_id", :uuid, hd(orgs)},
      {"member_id", :uuid, member},
      {"role", :text, "owner"},
      {"inserted_at", :timestamp, @ts}
    ])

    for state <- ~w(available scheduled completed retryable) do
      put(conn, "oban_jobs", [
        {"state", :text, state},
        {"queue", :text, "default"},
        {"worker", :text, "Ket.Test.Worker"},
        {"args", :json, %{"state" => state}},
        {"tags", :array, ["x", state]},
        {"inserted_at", :timestamp, @ts},
        {"scheduled_at", :timestamp, @ts}
      ])
    end

    %{orgs: orgs, member: member}
  end

  defp migrate(args, opts \\ []) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out =
          capture_io(Keyword.get(opts, :input, ""), fn ->
            code =
              Ket.CLI.run(
                ["migrate" | args],
                Keyword.merge([tty: false, color: false, boot: [], env: %{}], opts)
              )

            send(me, {:code, code})
          end)

        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  defp count(conn, table), do: Copy.count(conn, table, nil)

  test "sqlite → postgres: FK order, self-reference, BLOB/UUID, JSON, Oban jobs; interrupted run resumes; bill.toml",
       %{tmp_dir: dir} do
    s = url("sqlite", dir)
    p = url("postgres", dir)
    src = fresh("sqlite", s)
    %{orgs: orgs, member: member} = fixture(src)
    Conn.close(src)

    File.write!(Path.join(dir, "bill.toml"), """
    schema = 1

    [app_db]
    kind = "sqlite"
    managed = false
    path = "/var/lib/ket/app.db"

    [env]
    KET_LOG_LEVEL = "debug"
    """)

    args = ["sqlite", "postgres", "--from-url", s, "--to-url", p, "--yes", "--batch-rows", "4"]

    # the second committed batch crashes the run mid-table: rows remain after its checkpoint
    stop = fn
      {"orgs", 8} -> raise "interrupted"
      _ -> :ok
    end

    assert {1, _, err} = migrate(args, on_batch: stop, cwd: dir)
    assert err =~ "interrupted"

    assert {0, out, _} = migrate(args, cwd: dir)
    assert out =~ "resuming run"
    assert out =~ "verified"
    assert out =~ "set KET_APP_DB_URL to the target URL (postgres://ket:[REDACTED]@"
    assert out =~ "ket secrets put KET_APP_DB_URL"
    refute out =~ "ket:ket@"

    dst = fresh("postgres", p)
    assert count(dst, "orgs") == 12
    assert count(dst, "environments") == 2
    # only available/scheduled/retryable jobs move
    assert count(dst, "oban_jobs") == 3

    %{rows: [[settings, name]]} =
      Conn.query!(dst, "SELECT settings, name FROM orgs WHERE id = $1", [List.last(orgs)])

    assert settings == %{"n" => 12, "tags" => ["a", "b"], "deep" => %{"x" => nil}}
    assert name == "Org ü 12"

    assert %{rows: [[<<0, 1, 2, 255, 128>>]]} =
             Conn.query!(dst, "SELECT totp_secret FROM members WHERE id = $1", [member])

    assert %{rows: [[@high]]} =
             Conn.query!(dst, "SELECT identity_link_env_id FROM environments WHERE id = $1", [
               @low
             ])

    assert %{rows: [[["x", "available"], @ts]]} =
             Conn.query!(dst, "SELECT tags, inserted_at FROM oban_jobs WHERE state = 'available'")

    # the oban_jobs sequence follows the copied ids
    %{rows: [[max]]} = Conn.query!(dst, "SELECT max(id) FROM oban_jobs")

    %{rows: [[next]]} =
      Conn.query!(dst, "SELECT nextval(pg_get_serial_sequence('oban_jobs', 'id'))")

    assert next > max

    bill = File.read!(Path.join(dir, "bill.toml"))
    assert bill =~ ~s(kind = "postgres")
    assert bill =~ ~s(url = { secret = "KET_APP_DB_URL", source = "pasted" })
    assert bill =~ ~s(KET_LOG_LEVEL = "debug")
    refute bill =~ "ket:ket"

    # a tampered target fails the verify with exit 3; the source is untouched
    Conn.query!(dst, "UPDATE orgs SET name = 'x' WHERE id = $1", [hd(orgs)])
    assert {3, _, err} = migrate(args ++ ["--verify-only"])
    assert err =~ "verify orgs"
    Conn.query!(dst, "DELETE FROM memberships")
    assert {3, _, err} = migrate(args ++ ["--verify-only"])
    assert err =~ "verify memberships: 1 source rows, 0 target rows"
    Conn.close(dst)

    src = fresh("sqlite", s)
    assert count(src, "orgs") == 12
    assert count(src, "oban_jobs") == 4
    Conn.close(src)
  end

  test "postgres → sqlite: values in the SQLite form; --restart empties the target first", %{
    tmp_dir: dir
  } do
    p = url("postgres", dir)
    s = url("sqlite", dir)
    src = fresh("postgres", p)
    %{member: member} = fixture(src)
    Conn.close(src)

    args = ["postgres", "sqlite", "--from-url", p, "--to-url", s, "--yes"]
    assert {0, out, _} = migrate(args)
    assert out =~ "verified"

    dst = fresh("sqlite", s)

    assert %{rows: [["blob", "blob", "2026-11-25T10:00:00.123456Z", 0]]} =
             Conn.query!(
               dst,
               "SELECT typeof(id), typeof(totp_secret), inserted_at, count(*) - 1 FROM members WHERE id = ?1",
               [{:blob, :binary.bin_to_list(member)}]
             )

    assert %{rows: [[~s(["x","retryable"])]]} =
             Conn.query!(dst, "SELECT tags FROM oban_jobs WHERE state = 'retryable'")

    # a target with rows and no checkpoint is refused; --restart empties it and copies again
    Conn.query!(dst, "DELETE FROM ket_migrate_runs")
    Conn.close(dst)
    assert {1, _, err} = migrate(args)
    assert err =~ "holds Ket rows and no checkpoint"
    assert {0, out, _} = migrate(args ++ ["--restart"])
    assert out =~ "verified"
  end

  test "refuses a source with a fresh node heartbeat, the same database twice, and a missing --to-url",
       %{tmp_dir: dir} do
    s = url("sqlite", dir)
    src = fresh("sqlite", s)
    now = System.system_time(:millisecond)
    Conn.query!(src, "INSERT INTO ket_node_heartbeats (node, seen_at) VALUES ('n1', ?1)", [now])

    t = url("sqlite", dir)
    assert {1, _, err} = migrate(["sqlite", "sqlite", "--from-url", s, "--to-url", t, "--yes"])
    assert err =~ "source is in use: a Ket node heartbeated"

    # an old beat (the node stopped long ago) does not block
    Conn.query!(src, "UPDATE ket_node_heartbeats SET seen_at = ?1", [now - 60_000])
    Conn.close(src)
    assert {0, _, _} = migrate(["sqlite", "sqlite", "--from-url", s, "--to-url", t, "--yes"])

    assert {2, _, err} = migrate(["sqlite", "sqlite", "--from-url", s, "--to-url", s, "--yes"])
    assert err =~ "same database"

    assert {2, _, err} = migrate(["sqlite", "postgres", "--from-url", s])
    assert err =~ "--to-url is required"

    assert {2, _, err} = migrate(["sqlite", "postgres", "--from-url", s, "--to-url", t])
    assert err =~ "not a postgres URL"
  end

  test "interactive: fields asked on a terminal, the configured app DB prefills the source", %{
    tmp_dir: dir
  } do
    s = url("sqlite", dir)
    src = fresh("sqlite", s)
    fixture(src)
    Conn.close(src)
    target = Path.join(dir, "new.db")

    # source path: empty answer keeps the prefill; target path; Proceed? y
    {code, out, err} =
      migrate(["sqlite", "sqlite"],
        tty: true,
        keys: false,
        boot: [app_db_url: s],
        input: "\n#{target}\ny\n"
      )

    assert code == 0, err
    assert out =~ "Proceed?"
    assert out =~ "orgs"
    assert out =~ "\r"
    assert out =~ "KET_APP_DB_URL=file:#{target}"
  end

  test "a source behind this build's schema is refused", %{tmp_dir: dir} do
    s = url("sqlite", dir)
    src = fresh("sqlite", s)
    Conn.query!(src, "DELETE FROM schema_migrations WHERE version = 20261225201000")
    Conn.close(src)
    t = url("sqlite", dir)
    assert {1, _, err} = migrate(["sqlite", "sqlite", "--from-url", s, "--to-url", t, "--yes"])
    assert err =~ "ket schema up"
  end

  test "a source without schema_migrations stays without it; a missing source file is not created",
       %{
         tmp_dir: dir
       } do
    s = url("sqlite", dir)
    {:ok, src} = Conn.open("sqlite", s, create: true)
    Conn.query!(src, "CREATE TABLE other (id INTEGER PRIMARY KEY)")
    Conn.close(src)
    t = url("sqlite", dir)

    assert {1, _, err} = migrate(["sqlite", "sqlite", "--from-url", s, "--to-url", t, "--yes"])
    assert err =~ "no Ket schema"

    {:ok, src} = Conn.open("sqlite", s)

    assert %{rows: [[0]]} =
             Conn.query!(
               src,
               "SELECT count(*) FROM sqlite_master WHERE name = 'schema_migrations'"
             )

    Conn.close(src)

    typo = Path.join(dir, "typo.db")

    assert {1, _, err} =
             migrate(["sqlite", "sqlite", "--from-url", "file:" <> typo, "--to-url", t, "--yes"])

    assert err =~ "no SQLite file"
    refute File.exists?(typo)
  end

  test "--json keeps stdout machine readable; a source changed between runs is refused; one file spelled twice is the same database",
       %{tmp_dir: dir} do
    s = url("sqlite", dir)
    src = fresh("sqlite", s)
    fixture(src)
    Conn.close(src)
    t = url("sqlite", dir)

    args = [
      "sqlite",
      "sqlite",
      "--from-url",
      s,
      "--to-url",
      t,
      "--yes",
      "--batch-rows",
      "4",
      "--json"
    ]

    stop = fn
      {"orgs", 8} -> raise "interrupted"
      _ -> :ok
    end

    assert {1, _, _} = migrate(args, on_batch: stop)

    # a row added below the cursor would be lost by a plain resume
    src = fresh("sqlite", s)

    put(src, "orgs", [
      {"id", :uuid, <<0::128>>},
      {"slug", :text, "late"},
      {"name", :text, "Late"},
      {"settings", :json, %{}},
      {"inserted_at", :timestamp, @ts},
      {"updated_at", :timestamp, @ts}
    ])

    Conn.close(src)
    assert {1, _, err} = migrate(args)
    assert err =~ "source changed since the run started (row counts differ in: orgs)"

    assert {0, out, err} = migrate(args ++ ["--restart"])
    assert err =~ "verified"
    lines = String.split(out, "\n", trim: true)
    assert lines != []
    assert Enum.all?(lines, &match?({:ok, %{"table" => _}}, Jason.decode(&1)))

    # `--restart` against the source under another spelling must not empty it
    same = "file:" <> Path.join([dir, ".", String.replace_prefix(s, "file:" <> dir <> "/", "")])
    assert same != s

    assert {2, _, err} =
             migrate([
               "sqlite",
               "sqlite",
               "--from-url",
               s,
               "--to-url",
               same,
               "--yes",
               "--restart"
             ])

    assert err =~ "same database"
    src = fresh("sqlite", s)
    assert count(src, "orgs") == 13
    Conn.close(src)
  end

  @tag :turso
  test "sqlite → turso (KET_TEST_TURSO_URL)", %{tmp_dir: dir} do
    s = url("sqlite", dir)
    src = fresh("sqlite", s)
    fixture(src)
    Conn.close(src)
    turso = System.fetch_env!("KET_TEST_TURSO_URL")

    assert {0, out, _} =
             migrate([
               "sqlite",
               "turso",
               "--from-url",
               s,
               "--to-url",
               turso,
               "--yes",
               "--restart"
             ])

    assert out =~ "verified"
  end

  describe "pieces" do
    test "order: FK parents first, oban_jobs last, self-references and cycles deferred" do
      t = fn fks -> %{columns: [], key: ["id"], fks: fks} end

      tables = %{
        "oban_jobs" => t.([]),
        "orgs" => t.([]),
        "projects" => t.([{"org_id", "orgs"}]),
        "envs" => t.([{"project_id", "projects"}, {"link_id", "envs"}]),
        "a" => t.([{"b_id", "b"}]),
        "b" => t.([{"a_id", "a"}])
      }

      {order, deferred} = Copy.order(tables)
      assert List.last(order) == "oban_jobs"
      assert Enum.find_index(order, &(&1 == "orgs")) < Enum.find_index(order, &(&1 == "projects"))
      assert Enum.find_index(order, &(&1 == "projects")) < Enum.find_index(order, &(&1 == "envs"))
      assert deferred["envs"] == ["link_id"]
      assert deferred["a"] == ["b_id"]
      refute Map.has_key?(deferred, "b")
    end

    test "values: Postgres ↔ SQLite forms and their comparison" do
      uuid = Ecto.UUID.bingenerate()
      assert Values.convert(uuid, :uuid, :sqlite) == {:blob, :binary.bin_to_list(uuid)}
      assert Values.convert({:blob, uuid}, :sqlite, :uuid) == uuid
      assert Values.convert(Ecto.UUID.cast!(uuid), :sqlite, :uuid) == uuid
      assert Values.convert(true, :bool, :sqlite) == 1
      assert Values.convert(0, :sqlite, :bool) == false
      assert Values.convert(%{"a" => [1]}, :json, :sqlite) == ~s({"a":[1]})
      assert Values.convert(~s({"a":[1]}), :sqlite, :json) == %{"a" => [1]}
      assert Values.convert("", :sqlite, :array) == []
      assert Values.convert(@ts, :timestamp, :sqlite) == "2026-11-25T10:00:00.123456Z"
      assert Values.convert("2026-11-25T10:00:00.123456Z", :sqlite, :timestamp) == @ts

      assert Values.convert("2026-11-25 10:00:00", :sqlite, :timestamptz) ==
               ~U[2026-11-25 10:00:00Z]

      assert Values.convert(3, :sqlite, :float) === 3.0
      assert Values.convert({:blob, "x"}, :sqlite, :sqlite) == {:blob, [?x]}
      assert Values.normalize({:blob, [?x]}) == Values.normalize({:blob, "x"})

      assert Values.normalize(~N[2026-11-25 10:00:00]) ==
               Values.normalize(~N[2026-11-25 10:00:00.000000])

      assert Values.pg_class("_jsonb", "A") == :array
      assert Values.pg_class("oban_job_state", "E") == :text
    end

    test "redact hides passwords and auth tokens" do
      assert AppDB.redact("postgres://u:secret@h:5432/db") == "postgres://u:[REDACTED]@h:5432/db"

      assert AppDB.redact("libsql://db.turso.io?authToken=abc") ==
               "libsql://db.turso.io?authToken=[REDACTED]"

      assert AppDB.redact("postgres://u@h/db?password=pw&sslpassword=x&ssl=true") ==
               "postgres://[REDACTED]@h/db?password=[REDACTED]&sslpassword=[REDACTED]&ssl=true"

      assert AppDB.redact("libsql://TOKEN@db.turso.io") == "libsql://[REDACTED]@db.turso.io"

      assert AppDB.kind_of("libsql+replica://h?authToken=x&path=/a") == "turso"
    end

    test "bill_update replaces only the [app_db] table" do
      text = "schema = 1\n\n[app_db]\nkind = \"postgres\"\nmanaged = true\n\n[env]\nA = \"1\"\n"
      out = AppDB.bill_update(text, %{kind: "sqlite", url: "file:/data/app.db"})

      assert out =~
               "[app_db]\nkind = \"sqlite\"\nmanaged = false\npath = \"/data/app.db\"\n\n[env]\nA = \"1\""

      assert AppDB.bill_update("schema = 1\n", %{kind: "turso"}) =~ "[app_db]\nkind = \"turso\""

      # a commented header is the same table; a quote or backslash in the path stays valid TOML
      out =
        AppDB.bill_update("[app_db]  # managed by setup\nkind = \"postgres\"\n", %{
          kind: "sqlite",
          url: ~s(file:/data/a"b\\c.db)
        })

      assert out ==
               ~s([app_db]  # managed by setup\nkind = "sqlite"\nmanaged = false\npath = "/data/a\\"b\\\\c.db")
    end
  end

  test "Ket.Boot.Heartbeat names this node" do
    assert Heartbeat.name() =~ "#{node()}/"
  end
end
