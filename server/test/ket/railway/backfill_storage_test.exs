defmodule Ket.Railway.BackfillStorageTest do
  # #564 (27 §7.4, §8.1): a Railway backfill read from Ket.Test.FakeRailway in 6-hour chunks lands in krm_samples
  # through the krm WAL encoding and fills the 1 m, 1 h and 1 d rollups on every shared-suite backend (ClickHouse,
  # DuckDB; Doris through the statement goldens of Ket.Railway.BackfillGoldenTest).
  use Ket.AnalyticsCase, repo: true

  alias Ket.Ingest.Rows
  alias Ket.Krm.{IngestState, Monitor, Rollup}
  alias Ket.QueryFixture, as: F
  alias Ket.{Railway, Tenancy}
  alias Ket.Railway.{Budget, Env, Poller}
  alias Ket.Test.FakeRailway

  @env_fixture Path.expand("../../fixtures/railway/env/new.json", __DIR__)
  @project "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
  @environment "c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71"
  @service "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6"
  @r1 "0f1e2d3c-4b5a-4968-8776-655443322110"
  @hour 3_600_000
  @day 86_400_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    saved = Application.get_env(:ket, Ket.Railway)
    fake = FakeRailway.start()
    rw = @env_fixture |> File.read!() |> Jason.decode!() |> Env.read()
    Application.put_env(:ket, Ket.Railway, env: rw, api_url: fake.url, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
    end)

    IngestState.reset()
    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-backfill-" <> suffix
    on_exit(fn -> Budget.reset(Budget.key(token)) end)

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: @project,
      environment_id: @environment,
      service_id: @service
    })

    instances = [%{"id" => @r1, "region" => "europe-west4-drams3a", "status" => "RUNNING"}]

    FakeRailway.respond(fake, "KetInstances", fn _, _ ->
      %{
        "environment" => %{
          "name" => "production",
          "serviceInstances" => %{
            "edges" => [
              %{
                "node" => %{
                  "serviceId" => @service,
                  "serviceName" => "ket",
                  "region" => "europe-west4-drams3a",
                  "domains" => %{"serviceDomains" => [], "customDomains" => []},
                  "latestDeployment" => %{
                    "id" => "dep-1",
                    "status" => "SUCCESS",
                    "instances" => instances
                  }
                }
              }
            ]
          }
        }
      }
    end)

    FakeRailway.respond(fake, "KetMetrics", fn vars, _ ->
      tags = %{
        "deploymentInstanceId" => @r1,
        "deploymentId" => "dep-1",
        "region" => "europe-west4-drams3a"
      }

      %{
        "metrics" => [
          %{"measurement" => "CPU_USAGE", "tags" => tags, "values" => values(vars, 0.25)}
        ]
      }
    end)

    FakeRailway.respond(fake, "KetVolumes", fn _, _ ->
      %{"environment" => %{"volumeInstances" => %{"edges" => []}}}
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "rwb-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    check = %{kind: "project", project_id: @project, environment_id: @environment, workspaces: []}

    {:ok, i, _} =
      Railway.connect(%{org_id: org.id}, %{token: token, env_id: env.id}, check, "test")

    now = System.system_time(:millisecond)
    # one day instead of connect's seven
    {:ok, i} = Poller.backfill(i, [@service], 1, now)
    {:ok, bin} = Ket.ID.decode(env.id, "env")

    %{
      fx: fx,
      i: i,
      env: env,
      uuid: Ecto.UUID.cast!(bin),
      now: now,
      opts: [conn: fx.w, database: fx.db]
    }
  end

  defp values(vars, v) do
    {:ok, from, _} = DateTime.from_iso8601(vars["startDate"])
    {:ok, to, _} = DateTime.from_iso8601(vars["endDate"])
    step = vars["sampleRateSeconds"] || 30
    first = div(DateTime.to_unix(from) + step - 1, step) * step
    for ts <- first..DateTime.to_unix(to)//step, do: %{"ts" => ts, "value" => v}
  end

  # the batcher's encoding into the test database, as Ket.Krm.StorageTest writes
  defp sink(c) do
    fn env_id, entries ->
      for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
        {_n, data} = Rows.encode(table, env_id, es)

        :ok =
          Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
            columns: Rows.columns(table),
            conn: c.fx.w
          )
      end

      :ok
    end
  end

  defp rollups(c, m, res, metric) do
    {:ok, mon} = Ket.ID.decode(m.id, "krm")
    table = Ket.Analytics.dialect().final("#{c.fx.db}.krm_rollups")

    sql = """
    SELECT toUnixTimestamp64Milli(ts), v_min, v_max, v_sum, v_count
    FROM #{table}
    WHERE env_id = {e:UUID} AND monitor_id = {m:UUID} AND res = {res:UInt32} AND metric = {metric:String}
    ORDER BY ts
    """

    params = %{"e" => c.uuid, "m" => Ecto.UUID.cast!(mon), "res" => res, "metric" => metric}
    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, params}, conn: c.fx.w)
    Enum.map(rows, fn [ts | rest] -> [Rollup.int(ts) | Enum.map(rest, &Rollup.num/1)] end)
  end

  defp close?(a, b), do: abs(a - b) <= 1.0e-6 * max(abs(b), 1.0)

  test "a day of backfill fills the 1 m, 1 h and 1 d rollups of the replica and the service", c do
    {:ok, %{errors: errors}} =
      Poller.poll(c.i.id, c.now, sink: sink(c), nodes: [], force: true)

    assert errors == %{}
    assert Ket.Repo.get!(Ket.Integrations.Integration, c.i.id).cursor["backfill"] == %{}

    from = c.now - @day
    monitors = Ket.Repo.all(Monitor) |> Enum.filter(&(&1.env_id == c.env.id))
    svc = Enum.find(monitors, &(&1.name == "rw.ket"))
    replica = Enum.find(monitors, &(&1.name == "rw.ket.0f1e2d3c"))

    for m <- [svc, replica], do: {:ok, _} = Rollup.reroll(c.env.id, m.id, from, c.now, c.opts)

    for m <- [svc, replica] do
      minutes = rollups(c, m, 60, "container.cpu.usage")

      # every 5-minute backfill sample has its minute, plus the live 30 s samples of the last 10 minutes
      assert length(minutes) >= 287
      assert Enum.all?(minutes, fn [_, mn, mx | _] -> mn == 0.25 and mx == 0.25 end)

      hours = rollups(c, m, 3600, "container.cpu.usage")
      assert length(hours) in 24..26

      for [ts, _, _, sum, n] <- hours, ts >= from + @hour, ts + @hour <= c.now - 10 * 60_000 do
        assert n == 12.0 and close?(sum, 3.0), "hour #{ts}: #{n} samples"
      end

      days = rollups(c, m, 86_400, "container.cpu.usage")
      assert days != [] and length(days) <= 2
      total = days |> Enum.map(&Enum.at(&1, 4)) |> Enum.sum()
      assert total == minutes |> Enum.map(&Enum.at(&1, 4)) |> Enum.sum()
    end
  end
end

defmodule Ket.Railway.BackfillGoldenTest do
  # #564 (27 §7.4, 11 §8): the statements a Railway backfill's re-roll runs at each level for one monitor over a
  # 6-hour chunk, pinned per dialect in test/support/golden/<dialect>/railway (KET_GOLDEN_UPDATE=1 rewrites them).
  # Doris has no server in the tests (R-25), so these goldens are its proof.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Krm.Rollup
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-000000000001"
  @mon "00000000-0000-0000-0000-000000000003"
  @chunk {1_796_443_200_000, 1_796_464_800_000}

  test "re-roll statements of a backfill chunk: raw → 1 m → 1 h → 1 d" do
    ctx = %{db: "ket", filter: {@env, @mon}}

    for src <- [0, 60, 3600] do
      fun = fn -> Rollup.statement(src, @chunk, ctx, nil) end
      Golden.check!("railway", {:backfill_reroll, src}, fn -> [fun.()] end)

      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), fun.().sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "source #{src}: no Doris equivalent"
    end
  end
end
