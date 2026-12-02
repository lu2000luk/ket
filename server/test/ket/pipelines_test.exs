defmodule Ket.PipelinesTest do
  # Oban (named Oban) and the app env are node-global: not async
  # ClickHouse only: it drives the ClickHouse store below Ket.Analytics; the DuckDB store is #195's (its own tests)
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  import ExUnit.CaptureLog

  alias Ket.{Actor, Ops, Pipelines, QueryFixture, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Pipelines.{Destination, Run}
  alias Ket.Pipelines.Jobs.Export
  alias Ket.Tenancy.{Member, Membership}

  @window ~U[2026-03-01 10:00:00.000000Z]
  @key_id "AKIDMARKER4242"
  @secret "SeCrEtMaRkEr/9999+xyz"

  setup do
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

    previous = Application.get_env(:ket, Pipelines)
    on_exit(fn -> restore(previous) end)

    configure(ch, [])
    prefix = "#{ch.db}/out"

    %{admin: admin, env: env.id, other: other.id, ch: ch, prefix: prefix}
  end

  defp configure(ch, extra) do
    Application.put_env(
      :ket,
      Pipelines,
      [
        conn: ch.w,
        database: ch.db,
        canon_fn: ch.canon,
        allow_file_destinations: true,
        allow_hosts: ["127.0.0.1"]
      ]
      |> Keyword.merge(extra)
    )
  end

  defp restore(nil), do: Application.delete_env(:ket, Pipelines)
  defp restore(v), do: Application.put_env(:ket, Pipelines, v)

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

  defp perform(run_id, attempt \\ 1),
    do: Export.perform(%Oban.Job{args: %{"run_id" => run_id}, attempt: attempt, max_attempts: 8})

  defp runs, do: Repo.all(from r in Run, order_by: r.window_start)

  defp read_back(c, path) do
    Ch.query!(
      c.ch.w,
      "SELECT toString(uuid), event, distinct_id, properties FROM file({p:String}, 'Parquet') ORDER BY 1",
      %{"p" => path}
    ).rows
  end

  defp source(c) do
    Ch.query!(
      c.ch.w,
      """
      SELECT toString(uuid), event, distinct_id, toJSONString(properties) FROM #{c.ch.db}.events
      WHERE env_id = {env:UUID} AND received_at >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
        AND received_at < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      ORDER BY 1
      """,
      %{
        "env" => uuid(c.env),
        "from" => DateTime.to_unix(@window, :millisecond),
        "to" => DateTime.to_unix(@window, :millisecond) + 3_600_000
      }
    ).rows
  end

  defp file_path(c, run, name \\ nil),
    do: "#{c.prefix}/events/dt=2026-03-01/hour=10/#{name || "#{run.id}-0.parquet"}"

  defp fixture(c) do
    QueryFixture.events(c.ch, [
      {"e1", 1, "view", "2026-03-01 10:15:00", env: uuid(c.env), props: %{"plan" => "pro"}},
      {"e2", 2, "buy", "2026-03-01 10:59:59.999", env: uuid(c.env), props: %{"n" => 3}},
      # the next window, the previous one and another environment: never in this file
      {"e3", 1, "view", "2026-03-01 11:00:00", env: uuid(c.env)},
      {"e4", 1, "view", "2026-03-01 09:59:59.999", env: uuid(c.env)},
      {"e5", 3, "view", "2026-03-01 10:30:00", env: uuid(c.other)}
    ])
  end

  describe "round trip" do
    test "a window is exported to Parquet and reads back equal", c do
      fixture(c)
      assert {:ok, d} = create(c, %{tables: ["events", "users", "sessions"]})

      :ok = Pipelines.schedule(DateTime.add(@window, 3600 + 600))
      assert [%Run{status: :pending, window_start: @window} = run] = runs()
      assert :ok = perform(run.id)

      run = Repo.get!(Run, run.id)
      assert run.status == :succeeded
      assert run.tables["events"]["rows"] == 2
      assert run.destination_id == d.id

      exported = read_back(c, file_path(c, run))
      assert length(exported) == 2
      assert exported == source(c)
      assert Enum.map(exported, &Enum.at(&1, 1)) |> Enum.sort() == ["buy", "view"]

      [[manifest]] =
        Ch.query!(
          c.ch.w,
          "SELECT * FROM file({p:String}, 'RawBLOB')",
          %{
            "p" => file_path(c, run, "_manifest.json")
          },
          settings: [use_hive_partitioning: 0]
        ).rows

      manifest = Jason.decode!(manifest)

      assert %{"rows" => 2, "run_id" => id, "files" => [_], "schema_hash" => <<_::512>>} =
               manifest

      assert id == run.id
      assert manifest["min_received_at"] =~ "2026-03-01T10:15:00"
      assert manifest["max_received_at"] =~ "2026-03-01T10:59:59.999"
    end

    test "every table's export statement runs", c do
      fixture(c)
      tables = Pipelines.tables()
      assert {:ok, _} = create(c, %{tables: tables})
      :ok = Pipelines.schedule(DateTime.add(@window, 3600 + 600))
      [run] = runs()
      assert :ok = perform(run.id)
      assert %Run{status: :succeeded, tables: t} = Repo.get!(Run, run.id)
      assert Enum.sort(Map.keys(t)) == Enum.sort(tables)
    end
  end

  describe "interval bookkeeping" do
    test "each window gets exactly one run, contiguous and only after the lateness", c do
      assert {:ok, _} = create(c, %{})

      # 10:00-11:00 ends at 11:00, due at 11:10
      :ok = Pipelines.schedule(~U[2026-03-01 11:09:59Z])
      assert runs() == []

      :ok = Pipelines.schedule(~U[2026-03-01 13:10:00Z])
      :ok = Pipelines.schedule(~U[2026-03-01 13:10:00Z])
      :ok = Pipelines.schedule(~U[2026-03-01 13:30:00Z])
      starts = Enum.map(runs(), & &1.window_start)
      assert starts == [@window, ~U[2026-03-01 11:00:00.000000Z], ~U[2026-03-01 12:00:00.000000Z]]

      assert Enum.zip(runs(), tl(runs()))
             |> Enum.all?(fn {a, b} -> a.window_end == b.window_start end)

      assert length(all_enqueued(worker: Export)) == 3

      # a far backfill catches up 48 windows per tick
      :ok = Pipelines.schedule(~U[2026-03-10 00:00:00Z])
      assert length(runs()) == 51
      assert Enum.all?(Enum.drop(runs(), 3), & &1.backfill)
    end

    test "a failed attempt retries the same window without duplicating rows", c do
      fixture(c)
      assert {:ok, _} = create(c, %{})
      :ok = Pipelines.schedule(DateTime.add(@window, 4200))
      [run] = runs()

      # the first attempt fails inside ClickHouse after nothing was written
      configure(c.ch, canon_fn: "ket_canon_missing_#{System.unique_integer([:positive])}")
      assert {:error, message} = perform(run.id, 1)
      assert message =~ "clickhouse error"
      assert %Run{status: :pending, error: ^message, attempts: 1} = Repo.get!(Run, run.id)

      configure(c.ch, [])
      assert :ok = perform(run.id, 2)
      # a duplicate job for a finished run does nothing
      assert :ok = perform(run.id, 3)
      assert %Run{status: :succeeded, attempts: 2} = Repo.get!(Run, run.id)

      # an explicit rerun of the window overwrites its file
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: :failed])

      assert {:ok, %{status: :pending}} =
               Ops.run("exports.retry", c.admin, %{env_id: c.env, id: run.id})

      assert :ok = perform(run.id, 1)
      assert length(read_back(c, file_path(c, run))) == 2
      assert runs() |> length() == 1
    end

    test "the last failed attempt marks the run failed; cancel stops it", c do
      assert {:ok, _} = create(c, %{})
      :ok = Pipelines.schedule(~U[2026-03-01 12:10:00Z])
      [a, b] = runs()

      configure(c.ch, canon_fn: "ket_canon_missing_x")
      assert {:error, _} = perform(a.id, 8)
      assert %Run{status: :failed} = Repo.get!(Run, a.id)

      assert {:ok, %{status: :cancelled}} =
               Ops.run("exports.cancel", c.admin, %{env_id: c.env, id: b.id})

      configure(c.ch, [])
      assert :ok = perform(b.id)
      assert %Run{status: :cancelled} = Repo.get!(Run, b.id)

      assert {:error, %{code: :conflict}} =
               Ops.run("exports.cancel", c.admin, %{env_id: c.env, id: b.id})
    end
  end

  describe "env isolation" do
    test "another environment's target sees no destination or run", c do
      assert {:ok, d} = create(c, %{})
      :ok = Pipelines.schedule(~U[2026-03-01 11:10:00Z])
      [run] = runs()

      for {op, id} <- [
            {"export_destinations.get", d.id},
            {"export_destinations.update", d.id},
            {"export_destinations.delete", d.id},
            {"exports.get", run.id},
            {"exports.cancel", run.id},
            {"exports.retry", run.id}
          ] do
        assert {:error, %{code: :not_found}} = Ops.run(op, c.admin, %{env_id: c.other, id: id}),
               op
      end

      assert {:ok, %{destinations: []}} =
               Ops.run("export_destinations.list", c.admin, %{env_id: c.other})

      assert {:ok, %{runs: []}} = Ops.run("exports.list", c.admin, %{env_id: c.other})
      assert {:ok, %{runs: [_]}} = Ops.run("exports.list", c.admin, %{env_id: c.env})
    end

    test "data:export is required: a developer is refused", c do
      dev = Repo.insert!(%Member{email: "d@b.c"})
      org_id = c.admin.org_id
      Repo.insert!(%Membership{org_id: org_id, member_id: dev.id, role: "member"})

      prj = Tenancy.get_environment(c.env).project_id

      Repo.insert!(%Ket.Tenancy.ProjectGrant{
        project_id: prj,
        member_id: dev.id,
        role: "developer"
      })

      actor = %Actor{kind: :member, id: dev.id, org_id: org_id}

      assert {:error, %{code: :forbidden}} =
               Ops.run("export_destinations.list", actor, %{env_id: c.env})
    end
  end

  describe "destination validation" do
    test "private, loopback, metadata and malformed URLs are refused", c do
      configure(c.ch, allow_hosts: [])

      for url <- [
            "http://169.254.169.254/bucket",
            "http://127.0.0.1:9000/bucket",
            "http://10.0.0.5/bucket",
            "http://[::1]/bucket",
            "https://s3.example.com/b?x-amz=1",
            "https://user:pw@s3.example.com/b",
            "https://s3.example.com/{a,b}",
            "https://s3.example.com/a'b",
            "https://s3.example.com/a%27b",
            "https://s3.example.com/../b",
            "ftp://s3.example.com/b"
          ] do
        assert {:error, %{code: :invalid_input} = e} =
                 create(c, %{
                   kind: "s3",
                   url: url,
                   access_key_id: @key_id,
                   secret_access_key: @secret
                 }),
               url

        refute inspect(e) =~ @secret
      end

      assert Repo.all(Destination) == []
    end

    test "credentials are required for s3 and validated", c do
      assert {:error, %{code: :invalid_input}} =
               create(c, %{kind: "s3", url: "http://127.0.0.1:1/ketbucket"})

      assert {:error, %{code: :invalid_input}} =
               create(c, %{
                 kind: "s3",
                 url: "http://127.0.0.1:1/ketbucket",
                 access_key_id: "a'b",
                 secret_access_key: @secret
               })
    end

    test "file destinations need the install setting and a plain relative path", c do
      assert {:error, %{code: :invalid_input}} = create(c, %{url: "/etc/x"})
      assert {:error, %{code: :invalid_input}} = create(c, %{url: "a/../b"})
      assert {:error, %{code: :invalid_input}} = create(c, %{tables: ["events", "events"]})
      assert {:error, %{code: :invalid_input}} = create(c, %{tables: ["user_kv"]})

      assert {:error, %{code: :invalid_input}} =
               create(c, %{start_at: "2020-01-01T00:00:00Z"})

      configure(c.ch, allow_file_destinations: false)
      assert {:error, %{code: :invalid_input}} = create(c, %{})
    end

    test "a destination that becomes blocked fails its run without contacting it", c do
      assert {:ok, _} =
               create(c, %{
                 kind: "s3",
                 url: "http://127.0.0.1:1/ketbucket/ket",
                 access_key_id: @key_id,
                 secret_access_key: @secret
               })

      :ok = Pipelines.schedule(~U[2026-03-01 11:10:00Z])
      [run] = runs()

      configure(c.ch, allow_hosts: [])
      assert {:cancel, :destination_blocked} = perform(run.id)

      assert %Run{status: :failed, error: "destination address is blocked (loopback)"} =
               Repo.get!(Run, run.id)
    end
  end

  describe "credentials" do
    test "never in Op results, audit rows, job args, logs or run errors", c do
      fixture(c)

      {:ok, quick} =
        Ch.start_link(
          QueryFixture.conn() ++
            [
              settings: [
                s3_retry_attempts: 0,
                s3_connect_timeout_ms: 200,
                s3_max_unexpected_write_error_retries: 0
              ]
            ]
        )

      configure(c.ch, conn: quick)

      params = %{
        kind: "s3",
        url: "http://127.0.0.1:1/ketbucket/ket",
        access_key_id: @key_id,
        secret_access_key: @secret
      }

      log =
        capture_log([level: :debug], fn ->
          assert {:ok, d} = create(c, params)
          send(self(), {:dest, d})

          :ok = Pipelines.schedule(~U[2026-03-01 11:10:00Z])
          [run] = runs()
          # ClickHouse accepts the bound s3() statement and fails on the connection (S3_ERROR)
          assert {:error, message} = perform(run.id)
          assert message =~ "clickhouse error 499"
          send(self(), {:run, Repo.get!(Run, run.id)})

          assert {:ok, d2} =
                   Ops.run("export_destinations.get", c.admin, %{env_id: c.env, id: d.id})

          send(self(), {:get, d2})
        end)

      assert_received {:dest, d}
      assert_received {:run, run}
      assert_received {:get, got}

      stored = Repo.get!(Destination, d.id)
      assert stored.secret_access_key == @secret

      for text <- [
            log,
            inspect(d),
            inspect(got),
            inspect(stored),
            inspect(run),
            inspect(Repo.all(Entry)),
            inspect(Repo.all(Oban.Job))
          ] do
        refute text =~ @secret
        refute text =~ @key_id
      end

      assert [%{changes: changes, op: "export_destinations.create"}] = Repo.all(Entry)
      refute Map.has_key?(changes, "secret_access_key")
      assert [%{args: %{"run_id" => _} = args}] = all_enqueued(worker: Export)
      assert Map.keys(args) == ["run_id"]
    end

    test "agents cannot pass credentials and need approval", c do
      agent = %Actor{kind: :agent, id: "agt_x", org_id: c.admin.org_id, on_behalf_of: c.admin.id}

      assert {:error, %{code: :input_required}} =
               create(%{c | admin: agent}, %{
                 kind: "s3",
                 url: "http://127.0.0.1:1/ketbucket",
                 access_key_id: @key_id,
                 secret_access_key: @secret
               })

      assert {:error, %{code: :confirmation_required}} = create(%{c | admin: agent}, %{})
    end
  end

  defp all_enqueued(worker: worker),
    do: Repo.all(from j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id)
end
