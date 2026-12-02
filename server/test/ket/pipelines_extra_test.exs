defmodule Ket.PipelinesExtraTest do
  # batch export formats, selection, filters, templates, kinds, pause/resume, backfill, probe, cancel, telemetry,
  # webhooks; Ket.Storage and the presigned download route; ad-hoc exports. Oban and the app env are global.
  # ClickHouse only: it drives the ClickHouse store below Ket.Analytics; the DuckDB store is #195's (its own tests)
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.{Actor, Ops, Pipelines, QueryFixture, Storage, Tenancy}
  alias Ket.Analytics.CH.Editor, as: Users
  alias Ket.Pipelines.{AdhocExport, Destination, Export, Run, Sign}
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir
  @window ~U[2026-03-01 10:00:00.000000Z]
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @secret String.duplicate("s", 64)

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, other} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    ch = QueryFixture.setup_db()
    on_exit(fn -> QueryFixture.drop(ch) end)

    saved = for k <- [Pipelines, Storage, :boot], do: {k, Application.get_env(:ket, k)}

    on_exit(fn ->
      for {k, v} <- saved,
          do: if(v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k))
    end)

    Application.put_env(:ket, Pipelines,
      conn: ch.w,
      read_conn: ch.r,
      admin_conn: ch.w,
      database: ch.db,
      canon_fn: ch.canon,
      allow_file_destinations: true,
      allow_hosts: ["127.0.0.1", "localhost"]
    )

    Application.put_env(:ket, Storage, root: Path.join(dir, "objects"))

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(Application.get_env(:ket, :boot, []),
        secret_key_base: @secret,
        public_url: "https://ket.example.com",
        ch_url: "http://ket:ket@#{@host}:18123/#{ch.db}"
      )
    )

    %{
      admin: admin,
      prj: prj.id,
      env: env.id,
      other: other.id,
      ch: ch,
      prefix: "#{ch.db}/x",
      dir: dir
    }
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    {:ok, uuid} = Ecto.UUID.load(bin)
    uuid
  end

  defp create(c, params) do
    Ops.run(
      "export_destinations.create",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          kind: "file",
          url: c.prefix,
          tables: ["events"],
          interval: "hour",
          start_at: DateTime.to_iso8601(@window)
        },
        params
      )
    )
  end

  defp fixture(c) do
    QueryFixture.events(c.ch, [
      {"e1", 1, "view", "2026-03-01 10:15:00", env: uuid(c.env), props: %{"plan" => "pro"}},
      {"e2", 2, "buy", "2026-03-01 10:59:59.999", env: uuid(c.env), props: %{"n" => 3}},
      {"e3", 3, "view", "2026-03-01 10:20:00", env: uuid(c.env), props: %{"plan" => "free"}},
      {"e4", 1, "view", "2026-03-01 11:00:00", env: uuid(c.env)},
      {"e5", 3, "view", "2026-03-01 10:30:00", env: uuid(c.other)}
    ])
  end

  defp perform(run_id, attempt \\ 1),
    do:
      Ket.Pipelines.Jobs.Export.perform(%Oban.Job{
        args: %{"run_id" => run_id},
        attempt: attempt,
        max_attempts: 8
      })

  defp runs, do: Repo.all(from r in Run, order_by: r.window_start)

  defp first_run(_c) do
    :ok = Pipelines.schedule(DateTime.add(@window, 4200))
    [run | _] = runs()
    run
  end

  defp read(c, path, format, cols) do
    Ch.query!(
      c.ch.w,
      "SELECT #{cols} FROM file({p:String}, '#{format}') ORDER BY 1",
      %{"p" => path},
      settings: [use_hive_partitioning: 0]
    ).rows
  end

  defp jobs(worker),
    do: Repo.all(from j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id)

  describe "formats, selection, filters and templates" do
    test "gzip CSV with selected columns and an in filter, under a custom path template", c do
      fixture(c)

      assert {:ok, d} =
               create(c, %{
                 format: "csv",
                 compression: "gzip",
                 columns: %{"events" => ["uuid", "event", "distinct_id"]},
                 filters: %{"events" => [%{column: "event", op: "in", value: ["view"]}]},
                 path_template: "{env_id}/{table}/{year}/{month}/{day}/{hour}"
               })

      assert d.format == :csv
      run = first_run(c)
      assert :ok = perform(run.id)

      assert %Run{status: :succeeded, tables: %{"events" => %{"rows" => 2}}} =
               Repo.get!(Run, run.id)

      path = "#{c.prefix}/#{c.env}/events/2026/03/01/10/#{run.id}-0.csv.gz"
      rows = read(c, path, "CSVWithNames", "*")
      assert Enum.map(rows, &length/1) == [3, 3]
      assert rows |> Enum.map(&Enum.at(&1, 1)) == ["view", "view"]

      [[manifest]] =
        read(c, "#{c.prefix}/#{c.env}/events/2026/03/01/10/_manifest.json", "RawBLOB", "*")

      assert %{"format" => "csv", "compression" => "gzip", "columns" => cols} =
               Jason.decode!(manifest)

      assert Enum.map(cols, & &1["name"]) == ["uuid", "event", "distinct_id"]
    end

    test "zstd JSONEachRow with a numeric and a string filter", c do
      fixture(c)

      assert {:ok, _} =
               create(c, %{
                 format: "jsonl",
                 compression: "zstd",
                 columns: %{"events" => ["event", "distinct_id", "properties"]},
                 filters: %{
                   "events" => [
                     %{column: "event", op: "neq", value: "buy"},
                     %{column: "distinct_id", op: "contains", value: "1"}
                   ]
                 }
               })

      run = first_run(c)
      assert :ok = perform(run.id)
      path = "#{c.prefix}/events/dt=2026-03-01/hour=10/#{run.id}-0.jsonl.zst"
      assert [["view", _]] = read(c, path, "JSONEachRow", "event, distinct_id")
    end

    test "a filter or column the table lacks fails the run at once", c do
      fixture(c)

      assert {:ok, _} =
               create(c, %{filters: %{"events" => [%{column: "nope", op: "eq", value: 1}]}})

      run = first_run(c)
      assert {:cancel, :invalid_config} = perform(run.id)
      assert %Run{status: :failed, error: error} = Repo.get!(Run, run.id)
      assert error =~ "nope"
    end

    test "invalid shapes are refused at create", c do
      for {params, field} <- [
            {%{path_template: "../{table}"}, "path_template"},
            {%{path_template: "{nope}/x"}, "path_template"},
            {%{columns: %{"events" => ["bad name"]}}, "columns"},
            {%{columns: %{"nope" => ["x"]}}, "columns"},
            {%{filters: %{"events" => [%{column: "x", op: "in", value: []}]}}, "filters"},
            {%{format: "csv", kind: "http", url: "http://localhost:8123/", compression: "zstd"},
             "compression"},
            {%{tables: ["events", "users"], path_template: "dt={date}/hour={hour}"},
             "path_template"},
            {%{path_template: "{table}/dt={date}"}, "path_template"},
            {%{interval: "day", path_template: "{table}/{year}/{month}"}, "path_template"},
            {%{
               kind: "gcs",
               url: "https://s3.amazonaws.com/b",
               access_key_id: "a",
               secret_access_key: "b"
             }, "url"},
            {%{
               kind: "azure",
               url: "https://acct.blob.core.windows.net/c",
               access_key_id: "acct",
               secret_access_key: "not base64!"
             }, "secret_access_key"},
            {%{
               kind: "azure",
               url: "https://example.com/c",
               access_key_id: "acct",
               secret_access_key: Base.encode64("k")
             }, "url"},
            {%{kind: "http", url: "http://localhost:8123/{a,b}", compression: "none"}, "url"}
          ] do
        assert {:error, %{code: :invalid_input} = e} = create(c, params), inspect(params)
        assert inspect(e.details) =~ field, inspect({params, e.details})
      end
    end
  end

  describe "destination kinds" do
    test "http: ClickHouse POSTs JSONEachRow with Basic credentials", c do
      fixture(c)
      sink = "#{c.ch.db}.http_sink"
      Ch.query!(c.ch.w, "CREATE TABLE #{sink} (event String, distinct_id String) ENGINE = Memory")
      q = URI.encode("INSERT INTO #{sink} FORMAT JSONEachRow", &URI.char_unreserved?/1)

      assert {:ok, d} =
               create(c, %{
                 kind: "http",
                 url: "http://localhost:8123/?query=#{q}",
                 access_key_id: "ket",
                 secret_access_key: "ket",
                 format: "jsonl",
                 compression: "none",
                 columns: %{"events" => ["event", "distinct_id"]}
               })

      assert d.kind == :http
      run = first_run(c)
      assert :ok = perform(run.id)
      assert %Run{status: :succeeded} = Repo.get!(Run, run.id)

      assert Ch.query!(c.ch.w, "SELECT event FROM #{sink} ORDER BY event").rows ==
               [["buy"], ["view"], ["view"]]
    end

    test "s3, gcs and azure sinks are valid ClickHouse statements with bound parameters", c do
      base = %Destination{format: :parquet, compression: :zstd, env_id: c.env, interval: :hour}

      for d <- [
            %{
              base
              | kind: :s3,
                url: "https://b.s3.eu-west-1.amazonaws.com/p",
                access_key_id: "k",
                secret_access_key: "s"
            },
            %{
              base
              | kind: :gcs,
                url: "https://storage.googleapis.com/b/p",
                access_key_id: "k",
                secret_access_key: "s"
            },
            %{
              base
              | kind: :azure,
                url: "https://acct.blob.core.windows.net/cont/p",
                access_key_id: "acct",
                secret_access_key: Base.encode64("key")
            }
          ] do
        {sink, params} = Export.sink(d, "events/x.parquet", "Parquet")

        assert {:ok, _} =
                 Ch.query(c.ch.w, "EXPLAIN AST INSERT INTO FUNCTION #{sink} SELECT 1", params)

        refute sink =~ "windows.net"
        refute sink =~ "https"
      end

      azure = %{
        base
        | kind: :azure,
          url: "https://acct.blob.core.windows.net/cont/p/q",
          access_key_id: "acct",
          secret_access_key: Base.encode64("key")
      }

      {_, p} = Export.sink(azure, "events/f.parquet", "Parquet")
      assert p["acct_url"] == "https://acct.blob.core.windows.net"
      assert p["container"] == "cont"
      assert p["blob"] == "p/q/events/f.parquet"
    end

    test "every table, including group properties, flag exposures and heatmaps, exports", c do
      fixture(c)
      assert {:ok, _} = create(c, %{tables: Pipelines.tables()})
      run = first_run(c)
      assert :ok = perform(run.id)
      assert %Run{status: :succeeded, tables: t} = Repo.get!(Run, run.id)

      for table <- ~w(group_properties_latest flag_exposures heatmap_points),
          do: assert(Map.has_key?(t, table))
    end
  end

  describe "pause, resume, backfill" do
    test "a paused destination schedules nothing; resume catches up or skips", c do
      assert {:ok, d} = create(c, %{})

      assert {:ok, %{enabled: false}} =
               Ops.run("export_destinations.pause", c.admin, %{env_id: c.env, id: d.id})

      :ok = Pipelines.schedule(~U[2026-03-01 13:10:00Z])
      assert runs() == []

      assert {:ok, %{enabled: true}} =
               Ops.run("export_destinations.resume", c.admin, %{env_id: c.env, id: d.id})

      :ok = Pipelines.schedule(~U[2026-03-01 13:10:00Z])
      assert length(runs()) == 3

      {:ok, _} = Ops.run("export_destinations.pause", c.admin, %{env_id: c.env, id: d.id})

      assert {:ok, %{enabled: true, next_window_at: next}} =
               Ops.run("export_destinations.resume", c.admin, %{
                 env_id: c.env,
                 id: d.id,
                 skip_paused: true
               })

      assert DateTime.diff(DateTime.utc_now(), next) < 3600

      assert ["export_destinations.pause", "export_destinations.resume"] --
               Repo.all(from a in Ket.Audit.Entry, select: a.op) == []
    end

    test "backfill queues a bounded past range, skips or reruns existing windows", c do
      now = DateTime.utc_now()
      day = %{now | hour: 0, minute: 0, second: 0, microsecond: {0, 6}}
      start = DateTime.add(day, -2, :day)
      assert {:ok, d} = create(c, %{start_at: DateTime.to_iso8601(day)})

      args = %{
        env_id: c.env,
        id: d.id,
        from: DateTime.to_iso8601(start),
        to: DateTime.to_iso8601(day)
      }

      assert {:ok, %{created: 48, skipped: 0, requeued: 0}} =
               Ops.run("exports.backfill", c.admin, args)

      assert Enum.all?(runs(), & &1.backfill)
      assert {:ok, %{created: 0, skipped: 48}} = Ops.run("exports.backfill", c.admin, args)

      [first | _] = runs()
      Repo.update_all(from(r in Run, where: r.id == ^first.id), set: [status: :succeeded])

      assert {:ok, %{created: 0, requeued: 1, skipped: 47}} =
               Ops.run("exports.backfill", c.admin, Map.put(args, :rerun, true))

      assert %Run{status: :pending} = Repo.get!(Run, first.id)

      for bad <- [
            %{args | from: DateTime.to_iso8601(DateTime.add(now, -400, :day))},
            %{args | from: DateTime.to_iso8601(day), to: DateTime.to_iso8601(start)},
            %{
              args
              | from: DateTime.to_iso8601(day),
                to: DateTime.to_iso8601(DateTime.add(day, 1, :day))
            },
            %{args | from: DateTime.to_iso8601(DateTime.add(day, -60, :day))}
          ] do
        assert {:error, %{code: :invalid_input}} = Ops.run("exports.backfill", c.admin, bad)
      end

      assert {:error, %{code: :not_found}} =
               Ops.run("exports.backfill", c.admin, %{args | env_id: c.other})

      # egress (07 §3.9): a model needs an approval even outside production
      agent = %{c.admin | kind: :agent, id: "agt_x", on_behalf_of: c.admin.id}

      assert {:error, %{code: :confirmation_required}} =
               Ops.run("exports.backfill", agent, %{args | env_id: c.other})
    end
  end

  describe "probe, cancel, telemetry, webhooks" do
    test "export_destinations.test writes a file probe; a blocked address is reported", c do
      assert {:ok, d} = create(c, %{})

      assert {:ok, %{ok: true, removed: false, path: "_ket_probe/" <> _ = path}} =
               Ops.run("export_destinations.test", c.admin, %{env_id: c.env, id: d.id})

      assert [[_]] = read(c, "#{c.prefix}/#{path}", "RawBLOB", "*")

      configure_pipelines(allow_file_destinations: false)

      assert {:ok, %{ok: false, error: "file destinations are not enabled on this install"}} =
               Ops.run("export_destinations.test", c.admin, %{env_id: c.env, id: d.id})
    end

    test "cancelling a running run marks it cancelled; its failing attempt is not retried", c do
      fixture(c)
      assert {:ok, _} = create(c, %{})
      run = first_run(c)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: :running])

      assert {:ok, %{status: :cancelled}} =
               Ops.run("exports.cancel", c.admin, %{env_id: c.env, id: run.id})

      assert :ok = perform(run.id)
      assert %Run{status: :cancelled} = Repo.get!(Run, run.id)
    end

    test "a finished run emits telemetry and queues export.succeeded / export.failed", c do
      fixture(c)
      me = self()
      id = "exports-#{System.unique_integer()}"

      :telemetry.attach(
        id,
        [:ket, :exports, :run, :finish],
        fn _, m, meta, _ ->
          send(me, {:finish, m, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert {:ok, _} = create(c, %{})
      run = first_run(c)
      assert :ok = perform(run.id)
      assert_receive {:finish, %{rows: 3, duration_ms: ms}, %{status: :succeeded, kind: :file}}
      assert is_integer(ms)

      assert [%{args: %{"type" => "export.succeeded", "object" => obj}}] =
               jobs(Ket.Webhooks.Dispatch)

      assert obj["id"] == run.id
      refute inspect(obj) =~ "secret"

      assert {:ok, _} =
               create(c, %{
                 tables: ["users"],
                 start_at: DateTime.to_iso8601(@window),
                 description: "b"
               })

      :ok = Pipelines.schedule(DateTime.add(@window, 4200))
      [_, other] = runs() |> Enum.filter(&(&1.window_start == @window))
      configure_pipelines(canon_fn: "ket_canon_missing")
      assert {:error, _} = perform(other.id, 8)
      assert_receive {:finish, _, %{status: :failed}}
      assert Enum.any?(jobs(Ket.Webhooks.Dispatch), &(&1.args["type"] == "export.failed"))
    end
  end

  defp configure_pipelines(extra),
    do:
      Application.put_env(
        :ket,
        Pipelines,
        Keyword.merge(Application.get_env(:ket, Pipelines), extra)
      )

  describe "request signing" do
    test "SigV4 matches the AWS GET Object example" do
      headers =
        Sign.sigv4(
          "GET",
          "https://examplebucket.s3.amazonaws.com/test.txt",
          %{key: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"},
          now: ~U[2013-05-24 00:00:00Z],
          headers: [{"range", "bytes=0-9"}]
        )

      {_, auth} = List.keyfind(headers, "authorization", 0)
      assert auth =~ "Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request"
      assert auth =~ "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date"
      assert auth =~ "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
    end

    test "regions and Azure Shared Key headers" do
      assert Sign.region("bucket.s3.eu-west-1.amazonaws.com") == "eu-west-1"
      assert Sign.region("s3-us-west-2.amazonaws.com") == "us-west-2"
      assert Sign.region("acc.r2.cloudflarestorage.com") == "auto"
      assert Sign.region("minio.local") == "us-east-1"

      h =
        Sign.azure(
          "DELETE",
          "https://acct.blob.core.windows.net/c/x",
          %{account: "acct", key: Base.encode64("k")},
          now: ~U[2013-05-24 00:00:00Z]
        )

      # HMAC-SHA256("k", "DELETE" + 12 newlines (11 empty standard headers) + x-ms-date, x-ms-version + /acct/c/x),
      # computed outside Ket
      assert {"authorization", "SharedKey acct:o6Wno8+KExxfiXY+GhZh55niWuAlHOOZyr4nBKgGtq4="} =
               List.keyfind(h, "authorization", 0)

      assert {_, "Fri, 24 May 2013 00:00:00 GMT"} = List.keyfind(h, "x-ms-date", 0)
      assert {_, "2021-08-06"} = List.keyfind(h, "x-ms-version", 0)
    end
  end

  describe "Ket.Storage" do
    test "put, get, list, delete; keys are validated" do
      assert {:ok, 5} = Storage.put("org_1/prj_1/env_1/exports/2026/03/a.csv", "hello")

      assert {:ok, 6} =
               Storage.put(
                 "org_1/prj_1/env_1/exports/2026/03/b.csv",
                 Stream.map(["he", "llo!"], & &1)
               )

      assert {:ok, "hello"} = Storage.get("org_1/prj_1/env_1/exports/2026/03/a.csv")

      assert {:ok,
              [
                "org_1/prj_1/env_1/exports/2026/03/a.csv",
                "org_1/prj_1/env_1/exports/2026/03/b.csv"
              ]} =
               Storage.list("org_1/prj_1")

      assert :ok = Storage.delete("org_1/prj_1/env_1/exports/2026/03/a.csv")
      assert :ok = Storage.delete("org_1/prj_1/env_1/exports/2026/03/a.csv")
      assert {:error, :enoent} = Storage.get("org_1/prj_1/env_1/exports/2026/03/a.csv")

      for bad <- ["../x", "/abs", "a/../b", "a//b", "a b", "", "a/.."],
          do: assert({:error, :invalid_key} = Storage.put(bad, "x"), bad)

      # the FS backend contains keys itself too, even when called past the facade
      root = Path.join(System.tmp_dir!(), "ket-fs-#{System.unique_integer([:positive])}")

      for bad <- ["../x", "/abs", "a/../b", ""] do
        assert {:error, :invalid_key} = Storage.FS.put(root, bad, "x")
        assert {:error, :invalid_key} = Storage.FS.get(root, bad)
        assert {:error, :invalid_key} = Storage.FS.delete(root, bad)
        assert {:error, :invalid_key} = Storage.FS.list(root, bad, [])
        assert {:error, :invalid_key} = Storage.FS.local_path(root, bad)
      end

      refute File.exists?(root)

      at = ~U[2026-03-05 00:00:00Z]

      assert Storage.key(
               %{org_id: "o", project_id: "p", env_id: "e"},
               "exports",
               "exr_1",
               "csv",
               at
             ) ==
               "o/p/e/exports/2026/03/exr_1.csv"
    end

    test "presigned links verify, expire and cannot be altered; the route serves the file" do
      key = "o/p/e/exports/2026/03/f.csv"
      {:ok, _} = Storage.put(key, "a,b\r\n1,2\r\n")
      now = System.os_time(:second)

      assert {:ok, "https://ket.example.com/api/v1/objects/" <> token} =
               Storage.presign_get(key, 60, filename: "report.csv", now: now)

      assert {:ok, %{key: ^key, filename: "report.csv"}} = Storage.verify(token, now: now + 60)
      assert {:error, :expired} = Storage.verify(token, now: now + 61)

      [payload, sig] = String.split(token, ".")
      forged = Base.url_encode64(~s({"k":"o/p/e/other","e":#{now + 60},"f":"x"}), padding: false)
      assert {:error, :invalid} = Storage.verify(forged <> "." <> sig, now: now)
      assert {:error, :invalid} = Storage.verify(payload <> ".x", now: now)

      plug = KetWeb.PathDispatch.init(roles: [:api])
      conn = Plug.Test.conn(:get, "/api/v1/objects/" <> token) |> KetWeb.PathDispatch.call(plug)
      assert conn.status == 200
      assert conn.resp_body == "a,b\r\n1,2\r\n"

      assert Plug.Conn.get_resp_header(conn, "content-disposition") == [
               ~s(attachment; filename="report.csv")
             ]

      conn =
        Plug.Test.conn(:get, "/api/v1/objects/" <> payload <> ".bad")
        |> KetWeb.PathDispatch.call(plug)

      assert conn.status == 404

      {:ok, "https://ket.example.com/api/v1/objects/" <> old} =
        Storage.presign_get(key, 1, now: now - 10)

      conn = Plug.Test.conn(:get, "/api/v1/objects/" <> old) |> KetWeb.PathDispatch.call(plug)
      assert conn.status == 410
    end
  end

  describe "ad-hoc exports" do
    setup c do
      fixture(c)
      env = uuid(c.env)

      on_exit(fn ->
        {:ok, conn} = Ch.start_link(QueryFixture.conn())
        Users.drop(env, database: c.ch.db, conn: conn)
      end)

      :ok
    end

    defp adhoc(id), do: Pipelines.perform_adhoc(id, 1, 3)

    test "a SQL query streams to a CSV object; a link downloads it; the file expires", c do
      assert {:ok, %{id: id, status: :pending, filename: "by-event.csv"}} =
               Ops.run("exports.create", c.admin, %{
                 env_id: c.env,
                 source: %{
                   kind: "sql",
                   dialect: "clickhouse",
                   query: "SELECT event, count() AS n FROM events GROUP BY event ORDER BY event"
                 },
                 format: "csv",
                 filename: "by-event"
               })

      assert [_] = jobs(Ket.Pipelines.Jobs.Adhoc)

      assert {:error, %{code: :conflict}} =
               Ops.run("exports.download", c.admin, %{env_id: c.env, id: id})

      assert adhoc(id) == :ok, inspect(Repo.get!(AdhocExport, id).error)
      x = Repo.get!(AdhocExport, id)
      assert %AdhocExport{status: :succeeded, rows: 2} = x, inspect(x.error)
      assert {:ok, body} = Storage.get(x.storage_key)
      assert body == ~s("event","n"\r\n"buy",1\r\n"view",3\r\n)
      assert x.bytes == byte_size(body)

      assert {:ok, %{url: "https://ket.example.com/api/v1/objects/" <> _}} =
               Ops.run("exports.download", c.admin, %{env_id: c.env, id: id})

      # the link is a credential to the data: audited, and a model needs an approval (07 §3.9)
      assert [%{changes: %{"id" => [nil, ^id]}}] =
               Repo.all(from a in Ket.Audit.Entry, where: a.op == "exports.download")

      agent = %{c.admin | kind: :agent, id: "agt_x", on_behalf_of: c.admin.id}

      assert {:error, %{code: :confirmation_required}} =
               Ops.run("exports.download", agent, %{env_id: c.env, id: id})

      assert {:error, %{code: :confirmation_required}} =
               Ops.run("exports.create", agent, %{
                 env_id: c.other,
                 source: %{kind: "sql", dialect: "clickhouse", query: "SELECT 1"},
                 format: "csv"
               })

      assert {:ok, %{exports: [%{id: ^id}], next: nil}} =
               Ops.run("exports.list_adhoc", c.admin, %{env_id: c.env})

      assert {:error, %{code: :not_found}} =
               Ops.run("exports.get_adhoc", c.admin, %{env_id: c.other, id: id})

      assert Enum.any?(jobs(Ket.Webhooks.Dispatch), fn j ->
               j.args["type"] == "export.succeeded" and j.args["object"]["kind"] == "adhoc" and
                 j.args["object"]["download_url"] =~ "/api/v1/objects/"
             end)

      :ok = Pipelines.expire(DateTime.add(DateTime.utc_now(), 8, :day))
      assert {:error, :enoent} = Storage.get(x.storage_key)

      assert {:error, %{code: :gone}} =
               Ops.run("exports.download", c.admin, %{env_id: c.env, id: id})

      assert {:ok, %{expired: true}} =
               Ops.run("exports.get_adhoc", c.admin, %{env_id: c.env, id: id})
    end

    test "jsonl and parquet; another environment's rows are never visible", c do
      for format <- ["jsonl", "parquet"] do
        {:ok, %{id: id}} =
          Ops.run("exports.create", c.admin, %{
            env_id: c.env,
            source: %{kind: "sql", dialect: "clickhouse", query: "SELECT uuid FROM events"},
            format: format
          })

        assert adhoc(id) == :ok, inspect(Repo.get!(AdhocExport, id).error)
        assert %AdhocExport{status: :succeeded, rows: 4} = Repo.get!(AdhocExport, id)
      end
    end

    test "a KetQL export resolves cohort names and typed properties as sql.query does", c do
      Repo.insert!(%Ket.Cohorts.Cohort{
        project_id: c.prj,
        name: "Power users",
        kind: :static,
        definition: %{}
      })

      {:ok, %{id: id}} =
        Ops.run("exports.create", c.admin, %{
          env_id: c.env,
          source: %{
            kind: "sql",
            query:
              "SELECT countIf(inCohort('Power users')) AS p, countIf(properties.n > 2) AS n FROM events"
          },
          format: "csv"
        })

      assert adhoc(id) == :ok, inspect(Repo.get!(AdhocExport, id).error)
      x = Repo.get!(AdhocExport, id)
      assert x.status == :succeeded, inspect(x.error)
      assert {:ok, ~s("p","n"\r\n0,1\r\n)} = Storage.get(x.storage_key)
    end

    test "data:export alone cannot run a query: SQL needs sql:read and pii:read, an insight insights:read",
         c do
      only_export = %{c.admin | scopes: ["data:export"]}

      for {source, format} <- [
            {%{kind: "sql", query: "SELECT 1"}, "csv"},
            {%{kind: "insight", query: %{"kind" => "trends"}}, "json"}
          ] do
        assert {:error, %{code: :forbidden}} =
                 Ops.run("exports.create", only_export, %{
                   env_id: c.env,
                   source: source,
                   format: format
                 })
      end

      sql = %{env_id: c.env, source: %{kind: "sql", query: "SELECT 1"}, format: "csv"}

      # raw SQL rows are unmasked (OD-26): pii:read too
      assert {:error, %{code: :forbidden, details: %{permission: "pii:read"}}} =
               Ops.run(
                 "exports.create",
                 %{only_export | scopes: ["data:export", "sql:read"]},
                 sql
               )

      assert {:ok, _} =
               Ops.run(
                 "exports.create",
                 %{only_export | scopes: ["data:export", "sql:read", "pii:read"]},
                 sql
               )
    end

    test "a bad query fails without retry; the row limit applies; cancel stops it", c do
      {:ok, %{id: id}} =
        Ops.run("exports.create", c.admin, %{
          env_id: c.env,
          source: %{kind: "sql", dialect: "clickhouse", query: "SELECT nope FROM events"},
          format: "csv"
        })

      assert {:cancel, :failed} = adhoc(id)

      assert %AdhocExport{status: :failed, error: "query failed" <> _} =
               Repo.get!(AdhocExport, id)

      configure_pipelines(adhoc_max_rows: 1)

      {:ok, %{id: id}} =
        Ops.run("exports.create", c.admin, %{
          env_id: c.env,
          source: %{kind: "sql", dialect: "clickhouse", query: "SELECT uuid FROM events"},
          format: "csv"
        })

      assert {:cancel, :failed} = adhoc(id)

      assert %AdhocExport{error: "the result exceeds the export row limit"} =
               Repo.get!(AdhocExport, id)

      {:ok, %{id: id}} =
        Ops.run("exports.create", c.admin, %{
          env_id: c.env,
          source: %{kind: "sql", query: "SELECT 1"},
          format: "csv"
        })

      assert {:ok, %{status: :cancelled}} =
               Ops.run("exports.cancel_adhoc", c.admin, %{env_id: c.env, id: id})

      assert adhoc(id) == :ok, inspect(Repo.get!(AdhocExport, id).error)
      assert %AdhocExport{status: :cancelled, storage_key: nil} = Repo.get!(AdhocExport, id)

      for {source, format} <- [
            {%{kind: "sql", query: "SELECT 1"}, "json"},
            {%{kind: "insight", query: %{"kind" => "trends"}}, "parquet"},
            {%{kind: "insight", query: "SELECT 1"}, "json"},
            {%{kind: "sql", query: ""}, "csv"}
          ] do
        assert {:error, %{code: :invalid_input}} =
                 Ops.run("exports.create", c.admin, %{
                   env_id: c.env,
                   source: source,
                   format: format
                 }),
               inspect(source)
      end
    end

    test "an insight exports as CSV (series) or JSON", c do
      query = %{
        "kind" => "trends",
        "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-02"},
        "interval" => "day",
        "series" => [%{"event" => "view"}]
      }

      for format <- ["csv", "json"] do
        {:ok, %{id: id}} =
          Ops.run("exports.create", c.admin, %{
            env_id: c.env,
            source: %{kind: "insight", query: query},
            format: format
          })

        assert adhoc(id) == :ok, inspect(Repo.get!(AdhocExport, id).error)
        x = Repo.get!(AdhocExport, id)
        assert x.status == :succeeded, inspect(x.error)
        {:ok, body} = Storage.get(x.storage_key)

        if format == "csv",
          do: assert(body =~ "series,breakdown,bucket,value\r\n"),
          else: assert(%{"series" => [_ | _]} = Jason.decode!(body))
      end
    end
  end

  describe "review fixes" do
    test "an http csv/jsonl destination defaults to no compression; templates need their directories",
         c do
      assert {:ok, %{compression: :none}} =
               create(c, %{kind: "http", url: "http://localhost:8123/", format: "jsonl"})

      assert {:ok, _} =
               create(c, %{interval: "day", path_template: "{table}/{year}/{month}/{day}"})

      assert {:ok, _} = create(c, %{path_template: "x/dt={date}/h={hour}"})
    end

    test "cluster mode reads every shard", _c do
      assert Export.source("db", "events", nil) == {:ok, "db.events"}
      assert Export.source("db", "user_properties_latest", nil) == {:ok, "db.user_properties"}
      assert Export.source("db", "events", "main") == {:ok, "db.events_dist"}
      assert Export.source("db", "sessions", "main") == {:ok, "cluster('main', db.sessions)"}
      assert Export.source("db", "sessions", "x'); DROP") == {:error, :invalid_identifier}
    end

    test "statement limits never pass the run's deadline", _c do
      now = System.monotonic_time(:millisecond)
      assert {3_600, _} = Export.limits(nil)
      assert {s, t} = Export.limits(now + 10_000)
      assert s <= 10 and t == s * 1000 + 100_000
      assert {1, _} = Export.limits(now - 5_000)
      assert {3_600, _} = Export.limits(now + :timer.hours(5))
    end

    test "a filter value that is not a number or time fails the run as a setting error", c do
      fixture(c)

      assert {:ok, _} =
               create(c, %{
                 filters: %{"events" => [%{column: "received_at", op: "gte", value: "yesterday"}]}
               })

      run = first_run(c)
      assert {:cancel, :invalid_config} = perform(run.id)
      assert %Run{status: :failed, error: error} = Repo.get!(Run, run.id)
      assert error =~ "received_at"
    end

    test "changing the interval keeps windows aligned; backfill skips windows overlapping other runs",
         c do
      assert {:ok, fresh} = create(c, %{})

      assert {:ok, %{interval: :day, next_window_at: ~U[2026-03-01 00:00:00.000000Z]}} =
               Ops.run("export_destinations.update", c.admin, %{
                 env_id: c.env,
                 id: fresh.id,
                 interval: "day"
               })

      day = %{DateTime.utc_now() | hour: 0, minute: 0, second: 0, microsecond: {0, 6}}
      assert {:ok, d} = create(c, %{start_at: DateTime.to_iso8601(day)})
      yesterday = DateTime.add(day, -1, :day)

      assert {:ok, %{created: 24}} =
               Ops.run("exports.backfill", c.admin, %{
                 env_id: c.env,
                 id: d.id,
                 from: DateTime.to_iso8601(yesterday),
                 to: DateTime.to_iso8601(day)
               })

      # a cursor off the new interval's boundary is refused once there are runs
      Repo.update_all(from(x in Destination, where: x.id == ^d.id),
        set: [next_window_at: DateTime.add(day, 13, :hour)]
      )

      assert {:error, %{code: :invalid_input}} =
               Ops.run("export_destinations.update", c.admin, %{
                 env_id: c.env,
                 id: d.id,
                 interval: "day"
               })

      Repo.update_all(from(x in Destination, where: x.id == ^d.id), set: [next_window_at: day])

      assert {:ok, %{interval: :day}} =
               Ops.run("export_destinations.update", c.admin, %{
                 env_id: c.env,
                 id: d.id,
                 interval: "day"
               })

      assert {:ok, %{created: 1, skipped: 1, requeued: 0}} =
               Ops.run("exports.backfill", c.admin, %{
                 env_id: c.env,
                 id: d.id,
                 from: DateTime.to_iso8601(DateTime.add(day, -2, :day)),
                 to: DateTime.to_iso8601(day),
                 rerun: true
               })
    end

    test "a run left running by a lost attempt can be retried and runs again", c do
      fixture(c)
      assert {:ok, _} = create(c, %{})
      run = first_run(c)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: :running])

      # its job is still queued: not orphaned
      assert {:error, %{code: :conflict}} =
               Ops.run("exports.retry", c.admin, %{env_id: c.env, id: run.id})

      Repo.delete_all(Oban.Job)

      assert {:ok, %{status: :pending}} =
               Ops.run("exports.retry", c.admin, %{env_id: c.env, id: run.id})

      assert [_] = jobs(Ket.Pipelines.Jobs.Export)

      # an attempt that finds the run running ends the orphaned statements first
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: :running])
      assert :ok = perform(run.id, 2)
      assert %Run{status: :succeeded} = Repo.get!(Run, run.id)
    end

    test "integer filters compare exactly; a fractional or out-of-range value is a setting error",
         c do
      assert Export.base_type("Nullable(UInt64)") == {:integer, "UInt64"}
      assert Export.base_type("LowCardinality(Int8)") == {:integer, "Int64"}
      assert Export.base_type("UInt128") == {:integer, "UInt128"}
      assert Export.base_type("Float64") == :number
      fixture(c)

      assert {:ok, _} =
               create(c, %{
                 filters: %{
                   "events" => [%{column: "retention_days", op: "in", value: ["365", 7]}]
                 }
               })

      run = first_run(c)
      assert :ok = perform(run.id)

      assert %Run{status: :succeeded, tables: %{"events" => %{"rows" => 3}}} =
               Repo.get!(Run, run.id)

      for bad <- [1.5, -1, "1e3", 18_446_744_073_709_551_616] do
        Repo.delete_all(Run)
        Repo.delete_all(Destination)

        assert {:ok, _} =
                 create(c, %{
                   filters: %{"events" => [%{column: "retention_days", op: "eq", value: bad}]}
                 })

        run = first_run(c)
        assert {:cancel, :invalid_config} = perform(run.id), inspect(bad)
        assert %Run{status: :failed, error: error} = Repo.get!(Run, run.id)
        assert error =~ "retention_days"
      end
    end

    test "changing kind or host drops the stored credentials unless new ones come along", c do
      assert {:ok, d} =
               create(c, %{
                 kind: "http",
                 url: "http://localhost:8123/a",
                 format: "jsonl",
                 access_key_id: "user",
                 secret_access_key: @secret
               })

      update =
        &Ops.run("export_destinations.update", c.admin, Map.merge(%{env_id: c.env, id: d.id}, &1))

      # same endpoint, other path: kept
      assert {:ok, _} = update.(%{url: "http://localhost:8123/b"})
      assert %{secret_access_key: @secret} = Repo.get!(Destination, d.id)

      # new credentials in the same call: taken
      assert {:ok, _} =
               update.(%{
                 url: "http://127.0.0.1:8123/b",
                 access_key_id: "u2",
                 secret_access_key: "s2"
               })

      assert %{access_key_id: "u2", secret_access_key: "s2"} = Repo.get!(Destination, d.id)

      # another host without credentials: dropped, never sent there
      assert {:ok, _} = update.(%{url: "http://localhost:8123/b"})
      assert %{access_key_id: nil, secret_access_key: nil} = Repo.get!(Destination, d.id)
    end

    test "deleting a destination cancels its running run", c do
      fixture(c)
      assert {:ok, d} = create(c, %{})
      run = first_run(c)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: :running])

      assert {:ok, _} = Ops.run("export_destinations.delete", c.admin, %{env_id: c.env, id: d.id})
      assert %Run{status: :cancelled, finished_at: %DateTime{}} = Repo.get!(Run, run.id)
      assert :ok = perform(run.id)
      assert %Run{status: :cancelled} = Repo.get!(Run, run.id)
    end

    test "the hourly expiry removes partial files of killed writes", _c do
      {:ok, _} = Storage.put("o/p/e/exports/2026/03/done.csv", "x")
      {:ok, done} = Storage.local_path("o/p/e/exports/2026/03/done.csv")
      old = done <> ".tmp-old"
      fresh = done <> ".tmp-new"
      File.write!(old, "partial")
      File.write!(fresh, "partial")
      File.touch!(old, System.os_time(:second) - 7_200)

      assert :ok = Pipelines.expire()
      refute File.exists?(old)
      assert File.exists?(fresh)
      assert File.exists?(done)
    end

    test "egress-capable Ops are labelled egress", _c do
      for m <- [Ket.Ops.ExportDestinations.Test, Ket.Ops.Exports.Backfill],
          do: assert(m.__op__().risk == :egress)
    end
  end
end
