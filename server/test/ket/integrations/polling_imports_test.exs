defmodule Ket.Integrations.PollingImportsTest do
  # #244, #245 (12 §9): the polling import kinds through the integrations framework, with recorded API answers
  # behind fake vendors, the memory WAL and a real DuckDB file (what an overlapping poll already stored). Umami and
  # Matomo events land with stable uuids and are written once; a visit that grows adds its new actions only; rate
  # limits are waited out; Matomo without its Visits Log is degraded and imports totals; Plausible fills
  # `imported_aggregates` within its hourly budget. The framework: polls start by themselves, slices snooze, polls
  # and a backfill overlap, a lost run is ended, `import.lag`. Oban, the app env and DuckDB are node-global.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog
  import Ket.DuckDBFixture, only: [q: 2]

  alias Ket.AlertRules.{Metrics, Rule}
  alias Ket.Analytics.DuckDB
  alias Ket.Ingest.Rows
  alias Ket.{IngestWALMemory, Integrations, Repo}
  alias Ket.Integrations.{Imports, Integration, Run}
  alias Ket.Integrations.Imports.{Client, Dedupe}
  alias Ket.Integrations.Kinds.{Matomo, Plausible, Umami}
  alias Ket.Test.{ConnectorsFixture, FakeImports}

  @kinds [Umami, Matomo, Plausible]

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    IngestWALMemory.reset()
    fx = Ket.DuckDBFixture.start(name: Ket.Analytics.DuckDB.Owner)
    Ket.Analytics.put_backend(:duckdb)
    for k <- @kinds, do: Application.put_env(:ket, k, allow_hosts: ["localhost"])
    on_exit(fn -> for k <- @kinds, do: Application.delete_env(:ket, k) end)
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}
    Map.merge(c, %{target: target, duck: fx.duck})
  end

  defp install(c, kind, config, creds) do
    config = Map.put(config, "request_interval_ms", 0)
    attrs = %{kind: kind, name: kind, config: config, credentials: creds}
    {:ok, i, _} = Integrations.create(c.target, attrs, "test")
    i
  end

  defp umami(c, f, config \\ %{}) do
    config =
      Map.merge(
        %{"host" => f.url, "website_id" => "b59e9c65-ae32-47f1-8400-119fcf4861c4"},
        config
      )

    install(c, "umami", config, %{"username" => "ada", "password" => "pw"})
  end

  defp matomo(c, f, config \\ %{}) do
    config =
      Map.merge(
        %{"url" => f.url, "site_id" => "3", "custom_dimensions" => %{"1" => "plan"}},
        config
      )

    install(c, "matomo", config, %{"token_auth" => "matomo-token"})
  end

  defp plausible(c, f, config \\ %{}, name \\ "plausible") do
    config = Map.merge(%{"host" => f.url, "site_id" => "shop.test"}, config)
    config = Map.put(config, "request_interval_ms", 0)

    attrs = %{
      kind: "plausible",
      name: name,
      config: config,
      credentials: %{"api_key" => "stats-key"}
    }

    {:ok, i, _} = Integrations.create(c.target, attrs, "test")
    i
  end

  defp run!(c, i, kind, params \\ %{}) do
    {:ok, run} = Integrations.start_run(c.target, i.id, kind, params, "test")
    {Integrations.perform_run(run.id), Repo.get!(Run, run.id)}
  end

  defp reload(i), do: Repo.get!(Integration, i.id)

  # what the batchers would do: the WAL's events in the events table; returns their maps
  defp flush(c) do
    events = for {_env, list} <- IngestWALMemory.appended(), ev <- list, do: ev
    rows = Enum.flat_map(events, &Rows.rows(:events, c.env, &1))

    if rows != [],
      do:
        :ok =
          Ket.Analytics.insert("events", rows,
            columns: Rows.columns(:events),
            types: Rows.types(:events)
          )

    IngestWALMemory.reset()

    for r <- rows do
      r = Rows.columns(:events) |> Enum.zip(r) |> Map.new()
      Map.update!(r, "properties", &if(is_binary(&1), do: Jason.decode!(&1), else: &1))
    end
  end

  # the fixture's times moved to `at` (its first event)
  defp shift(rows, keys, at) do
    first = rows |> Enum.map(&dt(&1[hd(keys)])) |> Enum.min(DateTime)
    by = DateTime.diff(at, first)

    for r <- rows, do: Enum.reduce(keys, r, fn k, r -> Map.update!(r, k, &moved(&1, by)) end)
  end

  defp moved(s, by), do: s |> dt() |> DateTime.add(by) |> DateTime.to_iso8601()

  defp dt(s) do
    {:ok, at, _} = DateTime.from_iso8601(s)
    at
  end

  defp later(visits, by) do
    for v <- visits do
      v
      |> Map.update!("firstActionTimestamp", &(&1 + by))
      |> Map.update!("lastActionTimestamp", &(&1 + by))
      |> Map.update!("actionDetails", &moved_actions(&1, by))
    end
  end

  defp moved_actions(as, by), do: for(a <- as, do: Map.update!(a, "timestamp", &(&1 + by)))

  describe "umami" do
    setup do
      events = FakeImports.fixture("umami_events")
      sessions = FakeImports.fixture("umami_sessions")
      data = %{"7a0e1c50-6f0a-4b53-9d6c-3f2f9f5a0003" => FakeImports.fixture("umami_event_data")}
      %{f: FakeImports.umami(events, sessions, data), events: events, sessions: sessions}
    end

    @backfill %{"from" => "2026-11-28T00:00:00Z", "to" => "2026-12-03T00:00:00Z"}

    test "a backfill maps events, sessions and identities, and a second one writes nothing", c do
      i = umami(c, c.f, %{"consent_basis" => "source_collected_marketing"})

      assert {:ok, %{ok: true, details: %{"website" => "Shop"}}} =
               Integrations.test(c.target, %{id: i.id}, "t")

      {:ok, run} = run!(c, i, :backfill, @backfill)
      assert %{status: :ok, error: nil, stats: %{"written" => 5}} = run

      rows = flush(c)
      by = Map.new(rows, &{&1["properties"]["$import_id"], &1})
      view = by["7a0e1c50-6f0a-4b53-9d6c-3f2f9f5a0001"]
      assert view["event"] == "$pageview" and view["source"] == "import:umami"

      assert %{
               "country_code" => "IT",
               "region" => "25",
               "city" => "Milan",
               "browser" => "Chrome",
               "os" => "macOS",
               "device_type" => "desktop",
               "utm_source" => "newsletter",
               "utm_campaign" => "winter",
               "pathname" => "/"
             } = view

      cart = by["7a0e1c50-6f0a-4b53-9d6c-3f2f9f5a0003"]
      assert cart["event"] == "add_to_cart"
      assert %{"sku" => "BT-9", "price" => 89.5, "gift" => true} = cart["properties"]

      # one visit is one session, named by when it started, and the person umami.identify named is a Ket user
      assert view["session_id"] == cart["session_id"]
      <<start::48, 7::4, _::bitstring>> = view["session_id"]
      assert start == DateTime.to_unix(~U[2026-12-01 10:00:00Z], :millisecond)
      ident = Enum.find(rows, &(&1["event"] == "$identify"))
      assert ident["distinct_id"] == "user-42"
      assert Enum.count(rows, &(&1["event"] == "$identify")) == 1

      # the performance row is not an event
      refute by["7a0e1c50-6f0a-4b53-9d6c-3f2f9f5a0005"]

      {:ok, again} = run!(c, i, :backfill, @backfill)
      assert %{"written" => 0, "seen" => 5} = again.stats
      assert flush(c) == []
      # nothing new: no event data is asked for again
      assert Enum.count(FakeImports.requests(c.f), &(elem(&1, 0) =~ "event-data")) == 1
      assert [[5, 5]] = q(c.duck, "SELECT count(*), count(DISTINCT uuid) FROM events")
    end

    test "windows with too many events are halved; pages are followed", c do
      i = umami(c, c.f, %{"window_events" => 100, "page_size" => 10})

      many =
        for n <- 1..150 do
          at = ~U[2026-12-01 06:00:00Z] |> DateTime.add(n * 300) |> DateTime.to_iso8601()

          hd(c.events)
          |> Map.merge(%{"id" => "e#{n}", "createdAt" => at, "visitId" => "v#{div(n, 5)}"})
        end

      FakeImports.put(c.f, :events, many)
      {:ok, run} = run!(c, i, :backfill, @backfill)
      assert run.status == :ok
      views = c |> flush() |> Enum.filter(&(&1["event"] == "$pageview"))
      assert length(views) == 150
      # a visit a window boundary cuts keeps one session
      assert views |> Enum.map(& &1["session_id"]) |> Enum.uniq() |> length() == 31
    end

    test "live polls overlap without duplicates, on their own, and a long 429 is waited out", c do
      i = umami(c, c.f)
      now = DateTime.utc_now()
      FakeImports.put(c.f, :events, shift(c.events, ["createdAt"], DateTime.add(now, -200)))

      FakeImports.put(
        c.f,
        :sessions,
        shift(c.sessions, ["lastAt", "firstAt"], DateTime.add(now, -200))
      )

      assert Integrations.start_due_pulls() == 1
      run = Repo.one!(from r in Run, where: r.integration_id == ^i.id and r.kind == :sync)
      # a poll and a backfill can run side by side, two polls cannot
      assert Integrations.start_due_pulls() == 0
      assert {:ok, _} = Integrations.start_run(c.target, i.id, :backfill, @backfill, "test")

      assert {:error, %{code: :conflict}} =
               Integrations.start_run(c.target, i.id, :backfill, @backfill, "test")

      assert Integrations.perform_run(run.id) == :ok
      assert length(flush(c)) == 5
      assert Integrations.start_due_pulls() == 0
      assert Integrations.start_due_pulls(System.system_time(:millisecond) + 60_000) == 1

      {:ok, run} = run_again(c, i)
      assert run.stats["written"] == 0
      assert flush(c) == []

      FakeImports.fail(c.f, [{429, [{"retry-after", "0"}]}])
      {:ok, run} = run_again(c, i)
      assert run.status == :ok

      # Umami asks for more than a minute: the run stays open and its job goes on later
      FakeImports.fail(c.f, [{429, [{"retry-after", "90"}]}])

      assert {{:more, 90}, %{status: :running, stats: %{"rate_limited" => 1}} = run} =
               run_again(c, i)

      assert {:snooze, 90} = snoozed(c, run)
    end

    defp run_again(c, i) do
      from(r in Run,
        where: r.integration_id == ^i.id and r.kind == :sync and r.status == :running
      )
      |> Repo.update_all(set: [status: :cancelled])

      run!(c, i, :sync)
    end

    defp snoozed(c, run) do
      FakeImports.fail(c.f, [{429, [{"retry-after", "90"}]}])
      Ket.Integrations.Jobs.Run.perform(%Oban.Job{args: %{"run_id" => run.id}})
    end

    test "an event whose data Umami does not answer is not written without it", c do
      i = umami(c, c.f)
      later = DateTime.add(DateTime.utc_now(), -200)
      FakeImports.put(c.f, :events, shift(c.events, ["createdAt"], later))
      FakeImports.put(c.f, :sessions, shift(c.sessions, ["lastAt", "firstAt"], later))
      # login, events, sessions, then the event data
      FakeImports.fail(c.f, [:pass, :pass, :pass, {500, []}])
      {:ok, run} = run!(c, i, :sync)
      assert %{status: :error, error: "Umami answered 500" <> _} = run
      # what came before it is in, and the poll shows as failed at once
      before = flush(c)
      assert before != [] and Enum.all?(before, &(&1["event"] != "add_to_cart"))

      assert %{status: :degraded, last_error: "the last poll failed: Umami answered 500" <> _} =
               reload(i)

      refute reload(i).cursor["live"]

      {:ok, run} = run!(c, i, :sync)
      assert run.status == :ok
      rest = flush(c)
      cart = Enum.find(rest, &(&1["event"] == "add_to_cart"))
      assert %{"sku" => "BT-9"} = cart["properties"]
      assert length(before) + length(rest) == 5
      assert %{status: :ok, last_error: nil} = reload(i)
    end

    test "an ended login token is renewed once; a server that ignores `page` ends the run", c do
      i = umami(c, c.f, %{"page_size" => 10})
      FakeImports.fail(c.f, [:pass, {401, []}])
      {:ok, run} = run!(c, i, :sync)
      assert run.status == :ok

      assert ["api/auth/login", "api/websites/" <> _, "api/auth/login" | _] =
               for({path, _} <- FakeImports.requests(c.f), do: path)

      at = DateTime.to_iso8601(~U[2026-12-01 06:00:00Z])

      FakeImports.put(
        c.f,
        :events,
        for(n <- 1..30, do: %{hd(c.events) | "id" => "e#{n}", "createdAt" => at})
      )

      FakeImports.put(c.f, :same_page, true)
      {:ok, run} = run!(c, i, :backfill, @backfill)
      assert run.error =~ "two pages of /events with the same rows"
    end

    test "a poll that cannot read what is stored writes nothing and keeps its cursor", c do
      i = umami(c, c.f)

      FakeImports.put(
        c.f,
        :events,
        shift(c.events, ["createdAt"], DateTime.add(DateTime.utc_now(), -200))
      )

      {:ok, _} = DuckDB.query({"DROP TABLE events", %{}}, conn: c.duck, write: true)
      {{:ok, run}, _log} = with_log(fn -> run!(c, i, :sync) end)
      assert run.error =~ "the import waits: the analytics database did not answer"
      assert IngestWALMemory.appended() == []
      refute reload(i).cursor["live"]

      # nor one whose writes are a whole poll behind; a backfill reads each window once
      assert {:error, "the import waits: writes" <> _} = Imports.flushed(i, :live, 60_000)
      assert Imports.flushed(i, :live, 59_000) == :ok
      assert Imports.flushed(i, :backfill, 60_000) == :ok
    end

    test "a wrong login says so, and never the password", c do
      i = umami(c, c.f)

      {:ok, _, _} =
        Integrations.update(c.target, i.id, %{credentials: %{"password" => "wrong-pw"}})

      {:ok, run} = run!(c, reload(i), :sync)
      assert run.status == :error
      assert run.error =~ "Umami refused the API key or login (401)"
      refute run.error =~ "wrong-pw"
    end
  end

  describe "matomo" do
    setup do
      visits = FakeImports.fixture("matomo_visits")
      %{f: FakeImports.matomo(visits), visits: visits}
    end

    @backfill %{"from" => "2026-12-01T00:00:00Z", "to" => "2026-12-06T00:00:00Z"}

    test "a backfill maps every action type, with stable ids", c do
      i = matomo(c, c.f, %{"consent_basis" => "source_collected_marketing"})
      {:ok, res} = Integrations.test(c.target, %{id: i.id}, "t")
      assert res.details == %{"site" => "Shop", "timezone" => "Europe/Rome", "visits_log" => "on"}

      {:ok, run} = run!(c, i, :backfill, @backfill)
      assert %{status: :ok, error: nil} = run
      rows = flush(c)

      assert rows |> Enum.map(& &1["event"]) |> Enum.sort() ==
               ~w($download $goal $identify $outlink $pageview $pageview $purchase $search Video/Play)

      one = fn name -> Enum.find(rows, &(&1["event"] == name)) end
      order = one.("$purchase")

      assert %{
               "revenue" => 129.5,
               "currency" => "EUR",
               "order_id" => "A-100",
               "products" => [%{"sku" => "BT-9", "quantity" => 2}]
             } = order["properties"]

      assert %{"category" => "Video", "action" => "Play", "value" => 12} =
               one.("Video/Play")["properties"]

      assert %{"goal" => "Newsletter", "goal_id" => "2"} = one.("$goal")["properties"]
      assert %{"query" => "boots", "results" => 7} = one.("$search")["properties"]
      assert %{"distinct_id" => "user-42"} = one.("$identify")

      view = Enum.find(rows, &(&1["pathname"] == "/" and &1["event"] == "$pageview"))
      assert %{"utm_campaign" => "winter", "country_code" => "IT", "city" => "Milan"} = view
      assert %{"browser" => "Safari", "device_type" => "mobile", "region" => "Lombardy"} = view
      assert rows |> Enum.map(& &1["session_id"]) |> Enum.uniq() |> length() == 2

      {:ok, again} = run!(c, i, :backfill, @backfill)
      assert %{"written" => 0, "seen" => 9} = again.stats
    end

    test "a growing visit adds only its new actions", c do
      i = matomo(c, c.f)
      now = System.system_time(:second)
      [visit, _] = later(c.visits, now - 200 - 1_796_378_400)
      {first, rest} = Enum.split(visit["actionDetails"], 2)

      FakeImports.put(c.f, :visits, [%{visit | "actionDetails" => first}])
      {:ok, _} = run!(c, i, :sync)
      before = flush(c)

      assert before |> Enum.map(& &1["event"]) |> Enum.sort() ==
               ~w($identify $pageview Video/Play)

      FakeImports.put(c.f, :visits, [%{visit | "actionDetails" => first ++ rest}])
      {:ok, run} = run!(c, i, :sync)
      new = flush(c)
      assert run.stats["written"] == 5

      assert new |> Enum.map(& &1["event"]) |> Enum.sort() ==
               ~w($download $goal $outlink $purchase $search)

      # the same visit, the same session
      assert (before ++ new) |> Enum.map(& &1["session_id"]) |> Enum.uniq() |> length() == 1
      assert %{status: :unknown} = reload(i)
    end

    test "a page PHP cannot build is asked for in halves", c do
      i = matomo(c, c.f, %{"page_size" => 40})
      FakeImports.fail(c.f, [{500, []}])
      {:ok, run} = run!(c, i, :sync)
      assert run.status == :ok

      assert ["40", "20"] =
               for({"Live." <> _, q} <- FakeImports.requests(c.f), do: q["filter_limit"])
    end

    test "with the Visits Log off it is degraded and imports totals, until the log is back", c do
      i = matomo(c, c.f)
      FakeImports.log_off(c.f, true)
      {:ok, run} = run!(c, i, :sync)
      assert %{status: :ok} = run
      assert run.stats["written"] > 0
      assert flush(c) == []

      i = reload(i)
      assert i.status == :degraded
      assert i.last_error =~ "Visits Log is turned off"
      assert i.cursor["mode"] == "aggregates"
      # the health check keeps it so
      assert Integrations.check(i).status == :degraded

      src =
        Imports.query_opts(
          %{env: c_env(c), env_id: c.env, project_id: c.project, org_id: c.org},
          "import:matomo"
        )

      assert src[:aggregate].ids == [i.id]

      # 09:00 in Rome is 08:00 UTC; the day's own total is a daily row
      assert [[8, 3.0]] =
               q(c.duck, """
               SELECT DISTINCT date_part('hour', bucket_start), value FROM imported_aggregates
               WHERE metric = 'visitors' AND value = 3
               """)

      assert [["{\"country\":\"\"}", 1.0], ["{\"country\":\"IT\"}", 3.0]] =
               q(c.duck, """
               SELECT DISTINCT dims, value FROM imported_aggregates
               WHERE metric = 'visitors_day' AND dims LIKE '{"country":%' ORDER BY dims
               """)

      # 15 minutes have not passed: the next poll only asks for the log
      FakeImports.requests(c.f)
      {:ok, _} = run!(c, i, :sync)
      assert [{"Live.getLastVisitsDetails", _}] = FakeImports.requests(c.f)

      FakeImports.log_off(c.f, false)
      {:ok, _} = run!(c, i, :sync)
      assert %{status: :ok, last_error: nil, cursor: %{"mode" => "live"}} = reload(i)
    end

    defp c_env(_c), do: %{settings: %{}}

    test "a refused token is the run's error", c do
      i = matomo(c, c.f)

      {:ok, _, _} =
        Integrations.update(c.target, i.id, %{credentials: %{"token_auth" => "bad-token"}})

      {:ok, run} = run!(c, reload(i), :sync)
      assert run.error =~ "Unable to authenticate"
      refute run.error =~ "bad-token"
    end
  end

  describe "plausible" do
    # one site in Rome: two hours of data yesterday and the day's totals
    defp stats(q, day) do
      offset = fn d -> if d in ["2026-03-29"], do: {"+01:00", "+02:00"}, else: offsets(d) end
      [from, to] = if q["date_range"] == "day", do: [day, day], else: q["date_range"]

      range = [
        "#{from}T00:00:00#{elem(offset.(from), 0)}",
        "#{to}T23:59:59#{elem(offset.(to), 1)}"
      ]

      {200, %{"results" => results(q, day), "meta" => %{}, "query" => %{"date_range" => range}}}
    end

    defp offsets(d) when d < "2026-03-29" or d > "2026-10-25", do: {"+01:00", "+01:00"}
    defp offsets(_), do: {"+02:00", "+02:00"}

    defp results(%{"metrics" => ["visitors"]}, _), do: [%{"dimensions" => [], "metrics" => [5]}]

    defp results(%{"dimensions" => [time | dims], "metrics" => m}, day) do
      t = if time == "time:day", do: day, else: day <> " 09:00:00"

      number = %{
        "visitors" => 5,
        "visits" => 8,
        "pageviews" => 20,
        "bounce_rate" => 25,
        "visit_duration" => 60,
        "events" => 3
      }

      row = fn values, k ->
        %{"dimensions" => [t | values], "metrics" => Enum.map(m, &(number[&1] * k))}
      end

      case dims do
        [] ->
          [row.([], 1)]

        ["visit:device"] ->
          [row.(["Desktop"], 1), row.(["Laptop"], 1)]

        ["visit:country", name] ->
          [row.(["IT", if(name =~ "city", do: "Milan", else: "Lombardy")], 1)]

        ["visit:source"] ->
          [row.(["Direct / None"], 1)]

        ["event:goal"] ->
          [row.(["Signup"], 1)]

        [_] ->
          [row.(["x"], 1)]
      end
    end

    defp value(c, metric, dims \\ "{}") do
      case q(
             c.duck,
             "SELECT value FROM imported_aggregates WHERE metric = '#{metric}' AND dims = '#{dims}'"
           ) do
        [[v]] -> v
        other -> other
      end
    end

    test "a poll imports hours and days with their breakdowns; a second one replaces them", c do
      today = Date.to_iso8601(Date.utc_today())
      f = FakeImports.plausible(&stats(&1, today))
      i = plausible(c, f)
      assert {:ok, %{ok: true}} = Integrations.test(c.target, %{id: i.id}, "t")

      for _ <- 1..2 do
        {:ok, run} = run!(c, i, :sync)
        assert %{status: :ok, error: nil} = run
        assert value(c, "visitors") == 5.0
        assert value(c, "visitors_day") == 5.0
        assert value(c, "bounces_day") == 2.0
        assert value(c, "duration_s_day") == 480.0
        # laptops are desktops, "Direct / None" is the empty source, a city has its country
        assert value(c, "visits_day", ~s({"device":"desktop"})) == 16.0
        assert value(c, "visits_day", ~s({"source":""})) == 8.0
        assert value(c, "visitors", ~s({"city":"Milan","within":"IT"})) == 5.0
        assert value(c, "events_day", ~s({"goal":"Signup"})) == 3.0
      end

      # 09:00 in Rome; the DST of the day it runs does not matter here: the fake's offset is the one used
      {first, _} = offsets(today)
      hour = 9 - String.to_integer(String.slice(first, 0, 3))

      assert [[^hour]] =
               q(
                 c.duck,
                 "SELECT DISTINCT date_part('hour', bucket_start) FROM imported_aggregates WHERE metric = 'visits'"
               )
    end

    test "a poll after an outage reads every day since the last one, within `catch_up_days`", c do
      today = Date.utc_today()
      ago = &(today |> Date.add(-&1) |> Date.to_iso8601())
      f = FakeImports.plausible(&stats(&1, ago.(0)))
      i = plausible(c, f, %{"breakdowns" => []})

      first = fn ->
        {:ok, run} = run!(c, i, :sync)
        assert run.status == :ok
        [_today, {_, q} | _] = FakeImports.requests(f)
        hd(q["date_range"])
      end

      assert first.() == ago.(1)
      assert reload(i).cursor["live"] == %{"day" => ago.(0), "step" => 0}
      Integrations.merge_cursor(i.id, %{"live" => %{"day" => ago.(4), "step" => 0}})
      assert first.() == ago.(5)

      # a poll that goes on where one stopped two days ago: the steps before it have not read the days since
      stopped = %{"day" => ago.(4), "began" => ago.(2), "step" => 1}
      Integrations.merge_cursor(i.id, %{"live" => stopped})
      assert first.() == ago.(5)
      assert reload(i).cursor["live"]["day"] == ago.(2)

      Integrations.merge_cursor(i.id, %{"live" => %{"day" => ago.(90), "step" => 0}})
      assert first.() == ago.(31)
    end

    test "a disabled or deleted import still answers with its history", c do
      f = FakeImports.plausible(&stats(&1, "2026-12-01"))
      i = plausible(c, f)
      target = Map.put(c.target, :env, %{settings: %{}})
      aggregate = fn source -> Imports.query_opts(target, source)[:aggregate] end
      assert aggregate.("import:plausible").ids == [i.id]

      {:ok, _, _} = Integrations.update(c.target, i.id, %{enabled: false})
      assert aggregate.("import:plausible").ids == [i.id]
      assert %{status: "disabled"} = Enum.find(Imports.sources(target), &(&1.source == i.id))

      {:ok, _} = Integrations.delete(c.target, i.id)
      assert aggregate.("import:plausible").ids == [i.id]
      assert aggregate.(i.id).ids == [i.id]
      refute Enum.any?(Imports.sources(target), & &1.kind)

      # a new one takes over, so nothing counts twice
      new = plausible(c, f)
      assert aggregate.("import:plausible").ids == [new.id]
    end

    test "the hourly budget is shared by the installs of one key, and a backfill leaves room",
         c do
      today = Date.to_iso8601(Date.utc_today())
      f = FakeImports.plausible(&stats(&1, today))
      a = plausible(c, f, %{"requests_per_hour" => 20})
      b = plausible(c, f, %{"requests_per_hour" => 20}, "second")

      {{:more, wait}, run} =
        run!(c, a, :backfill, %{"from" => "2026-01-01T00:00:00Z", "to" => "2026-02-01T00:00:00Z"})

      assert run.stats["rate_limited"] == 1
      assert wait in 1..3605
      assert length(FakeImports.requests(f)) == 16

      # the live poll of the other install has the last 4, then goes on where it stopped next time
      {:ok, run} = run!(c, b, :sync)
      assert %{status: :ok, stats: %{"rate_limited" => 1}} = run
      assert length(FakeImports.requests(f)) == 4
      assert %{"live" => %{"step" => 2}} = reload(b).cursor

      # the vendor's own 429 ends the slice as well
      f2 = FakeImports.plausible(&stats(&1, today))
      d = plausible(c, f2, %{}, "third")
      FakeImports.fail(f2, List.duplicate({429, [{"retry-after", "0"}]}, 2))
      {:ok, run} = run!(c, d, :sync)
      assert run.stats["rate_limited"] == 1
    end

    test "a month over a clock change keeps each hour's own offset; refused breakdowns are skipped",
         c do
      f =
        FakeImports.plausible(fn q ->
          if "event:goal" in (q["dimensions"] || []),
            do: {400, %{"error" => "no goals"}},
            else: stats(q, "2026-03-30")
        end)

      i = plausible(c, f, %{"breakdowns" => ["goal", "browser"]})

      {:ok, run} =
        run!(c, i, :backfill, %{"from" => "2026-03-01T00:00:00Z", "to" => "2026-04-01T00:00:00Z"})

      assert %{status: :ok, stats: %{"skipped_breakdowns" => 2, "months" => 1}} = run

      assert [[7]] =
               q(
                 c.duck,
                 "SELECT DISTINCT date_part('hour', bucket_start) FROM imported_aggregates WHERE metric = 'visits'"
               )
    end

    test "a refused key fails the run, then the health check", c do
      f = FakeImports.plausible(&stats(&1, "2026-12-01"))
      i = plausible(c, f)
      {:ok, _, _} = Integrations.update(c.target, i.id, %{credentials: %{"api_key" => "old-key"}})
      {:ok, run} = run!(c, reload(i), :sync)
      assert run.error =~ "Plausible refused the Stats API key (401)"
      capture_log(fn -> for _ <- 1..3, do: Integrations.check(reload(i)) end)
      assert reload(i).status == :failing
    end
  end

  describe "the framework" do
    test "an import without an environment is refused: its polls could write nowhere", c do
      attrs = %{
        kind: "umami",
        name: "u",
        config: %{"website_id" => "b59e9c65-ae32-47f1-8400-119fcf4861c4"},
        credentials: %{"api_key" => "k"}
      }

      project = Map.delete(c.target, :env_id)
      assert {:error, %{code: :invalid_input} = e} = Integrations.create(project, attrs, "test")
      assert e.message =~ "set env_id in its config"
      {:ok, i, _} = Integrations.create(project, put_in(attrs.config["env_id"], c.env), "test")

      assert {:error, %{details: %{reason: "env_required"}}} =
               Integrations.update(project, i.id, %{config: %{"env_id" => nil}})

      # never polled: fresh for three intervals, then degraded
      now = DateTime.to_unix(i.inserted_at, :millisecond)
      assert Imports.freshness(Umami, i, now + 180_000) == :ok
      assert {:degraded, "no poll has finished" <> _} = Imports.freshness(Umami, i, now + 181_000)
    end

    test "a failing import whose key works again recovers, degraded until its next poll", c do
      f = FakeImports.umami([], [])
      i = umami(c, f)
      {:ok, _, _} = Integrations.update(c.target, i.id, %{credentials: %{"password" => "old"}})
      {:ok, _} = run!(c, reload(i), :sync)
      capture_log(fn -> for _ <- 1..3, do: Integrations.check(reload(i)) end)
      assert reload(i).status == :failing

      {:ok, _, _} = Integrations.update(c.target, i.id, %{credentials: %{"password" => "pw"}})
      capture_log(fn -> assert Integrations.check(reload(i)).status == :degraded end)
      assert Integrations.start_due_pulls() == 1
    end

    test "requests with one credential take turns, whichever run sends them" do
      f = FakeImports.plausible(fn _ -> {200, %{}} end)

      send = fn key ->
        Client.request(%{
          name: "Plausible",
          mod: Plausible,
          config: %{"request_interval_ms" => 60},
          credentials: %{"api_key" => key},
          pause_ms: 0,
          method: "POST",
          url: f.url <> "/api/v2/query",
          headers: [{"authorization", "Bearer stats-key"}],
          body: "{}"
        })
      end

      t0 = System.monotonic_time(:millisecond)

      assert [{:ok, _}, {:ok, _}, {:ok, _}] =
               Task.await_many(for _ <- 1..3, do: Task.async(fn -> send.("a") end))

      assert System.monotonic_time(:millisecond) - t0 >= 120
    end

    test "an overlap read that fails is an error, not an empty answer", c do
      at = "2026-12-01T10:00:00Z"

      {result, _} =
        with_log(fn ->
          Dedupe.stored(c.env, [{Ecto.UUID.generate(), at}], database: "missing")
        end)

      assert {:error, "the import waits" <> _} = result
    end

    test "a stale poll is degraded and `import.lag` measures it", c do
      f = FakeImports.umami([], [])
      i = umami(c, f)
      now = System.system_time(:millisecond)
      Integrations.merge_cursor(i.id, %{"polled_at" => now - 600_000})
      assert Integrations.check(reload(i)).status == :degraded
      assert reload(i).last_error =~ "last complete poll"

      rule = %Rule{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        metric: "import.lag",
        aggregation: "max",
        group_by: ["kind"],
        filters: %{}
      }

      assert {:ok, [{%{"kind" => "umami"}, lag}]} = Metrics.values(rule, [], DateTime.utc_now())
      assert_in_delta lag, 600, 5

      {:ok, _} = run!(c, i, :sync)
      assert %{status: :ok} = reload(i)
    end

    test "a run whose job is gone is ended with the reason", c do
      f = FakeImports.umami([], [])
      i = umami(c, f)
      {:ok, run} = Integrations.start_run(c.target, i.id, :sync, %{}, "test")
      Repo.update_all(Oban.Job, set: [state: "discarded"])
      Integrations.start_due_pulls()

      assert %{status: :error, error: "the node stopped during the run" <> _} =
               Repo.get!(Run, run.id)
    end

    test "scheduled polls are pruned after 2 days, other runs after 30", c do
      i = umami(c, FakeImports.umami([], []))
      old = DateTime.add(DateTime.utc_now(), -3, :day)

      for by <- ["system", "usr_1"] do
        Repo.insert!(%Run{
          integration_id: i.id,
          kind: :sync,
          status: :ok,
          created_by: by,
          started_at: old,
          finished_at: old
        })
      end

      assert Integrations.prune_runs() == 1
      assert [%{created_by: "usr_1"}] = Repo.all(from r in Run, where: r.integration_id == ^i.id)
    end
  end
end
