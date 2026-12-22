defmodule Ket.Integrations.CapTest do
  # The `cap` kind (12 §8, roadmap #242) against a fake capd answering recorded replies: share link, site key and
  # geo-stats imports are idempotent on every backend, an outage is filled in days without counting twice, tokens
  # verify, webhooks become incidents or an early poll, and the numbers reach Ops and alert rules. App env and Oban
  # are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{AlertRules, Integrations, Ops, Repo}
  alias Ket.AlertRules.{Imported, Incident, Metrics, Rule}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Integrations.{Integration, Run}
  alias Ket.Integrations.Kinds.Cap
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture
  alias Ket.Test.FakeStatusTools, as: Fake
  alias Ket.Webhooks.Dispatch

  @now ~U[2026-12-22 10:20:00.000Z]
  @day {~U[2026-12-22 00:00:00.000Z], ~U[2026-12-23 00:00:00.000Z]}
  @all {~U[2026-09-01 00:00:00.000Z], ~U[2026-12-23 00:00:00.000Z]}
  @key "d9256640cb53"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    Application.put_env(:ket, Aggregates, conn: F.db_conn(fx), database: fx.db)
    on_exit(fn -> Application.delete_env(:ket, Aggregates) end)

    Map.merge(c, %{
      fake: Fake.start(),
      target: %{org_id: c.org, project_id: c.project, env_id: c.env}
    })
  end

  defp install(c, config, creds, name \\ "cap") do
    {:ok, i, _} =
      Integrations.create(
        c.target,
        %{kind: "cap", name: name, config: config, credentials: creds},
        "test"
      )

    i
  end

  defp shared(c, config \\ %{}),
    do: install(c, config, %{"share_link" => "#{c.fake.url}/share/#{Fake.token()}"})

  defp sync(i, now \\ @now, args \\ %{}) do
    i = Repo.get!(Integration, i.id)
    {:ok, inst} = Integrations.resolved(i, i.env_id)
    args = Map.merge(%{kind: :sync, params: %{}, cursor: i.cursor}, args)

    with {:ok, stats, cursor} <- Cap.sync(inst, args, now: now) do
      Integrations.save_cursor(i.id, cursor)
      {:ok, stats, cursor}
    end
  end

  defp values(c, metrics, range, opts \\ []) do
    {:ok, series} = Aggregates.query(c.env, metrics, range, opts)
    Map.new(series, &{if(&1.labels == %{}, do: &1.metric, else: &1.labels), &1.value})
  end

  defp jobs, do: Repo.all(from r in Run, where: r.kind == :sync)

  test "a share link imports today, yesterday, 91 days and countries; importing again changes nothing",
       c do
    i = shared(c)
    assert {:ok, %{"site_keys" => 1, "errors" => []}, cursor} = sync(i)

    assert [{dim, %{"complete" => "2026-12-21", "since" => "2026-12-21"}}] =
             Map.to_list(cursor["keys"])

    assert dim =~ ~r/\Ashare:[0-9a-f]{12}\z/
    assert cursor["names"] == %{"site_key" => %{dim => "Sign-up form"}}
    # the token opens the statistics: it is stored nowhere but in the credentials
    refute Jason.encode!(cursor) =~ Fake.token()

    expected = %{
      "cap.challenges" => 155.0,
      "cap.verified" => 135.0,
      "cap.failed" => 20.0,
      "cap.rate_limited" => 3.0,
      "cap.avg_latency" => 812.0
    }

    assert values(c, Map.keys(expected), @day) == expected
    # 155 today, 220 yesterday, 400 and 100 in the days before
    assert %{"cap.challenges" => 875.0} = values(c, ["cap.challenges"], @all)

    assert values(c, ["cap.country"], @all, group_by: ["country"]) == %{
             %{"country" => "DE"} => 300.0,
             %{"country" => "IT"} => 55.0,
             %{"country" => "US"} => 20.0
           }

    before = values(c, Aggregates.metrics() -- ["cap.country"], @all)
    # the cursor lost: everything is read and written once more
    Integrations.save_cursor(i.id, %{})
    assert {:ok, _, _} = sync(i)
    assert values(c, Aggregates.metrics() -- ["cap.country"], @all) == before

    # a normal poll reads only today
    n = length(Fake.log(c.fake))
    assert {:ok, _, _} = sync(i)
    assert [{"GET", a}, {"GET", b}] = Enum.drop(Fake.log(c.fake), n)
    assert a =~ "chartDuration=today" and b =~ "geo-stats?chartDuration=today"
  end

  test "an outage is filled in days that take the place of half-read hours", c do
    i = shared(c, %{"backfill" => "none"})
    # the last poll before the outage: 19 December, 100 of its 100 challenges not all seen yet
    {:ok, inst} = Integrations.resolved(i, i.env_id)
    dims = %{"site_key" => share_dim(i)}

    :ok =
      Aggregates.write(inst, c.env, [
        %{
          metric: "cap.challenges",
          at: ~U[2026-12-19 08:00:00.000Z],
          seconds: 3600,
          dims: dims,
          value: 60
        }
      ])

    Integrations.save_cursor(i.id, %{
      "keys" => %{dims["site_key"] => %{"complete" => "2026-12-18", "since" => "2026-12-10"}}
    })

    assert {:ok, _, _} = sync(i)
    assert %{"cap.challenges" => 875.0} = values(c, ["cap.challenges"], @all)

    # just after midnight yesterday is not final yet; ten minutes later it is read once more
    midnight = ~U[2026-12-23 00:05:00.000Z]
    assert {:ok, _, cursor} = sync(i, midnight)
    assert cursor["keys"][dims["site_key"]]["complete"] == "2026-12-21"
    assert {:ok, _, cursor} = sync(i, DateTime.add(midnight, 600))
    assert cursor["keys"][dims["site_key"]]["complete"] == "2026-12-22"
  end

  defp share_dim(_i),
    do:
      "share:" <>
        (:crypto.hash(:sha256, Fake.token()) |> Base.encode16(case: :lower) |> binary_part(0, 12))

  test "an API key imports its site keys; countries are the growth of the all-time counts", c do
    i =
      install(c, %{"url" => c.fake.url <> "/", "site_keys" => [@key]}, %{"api_key" => "good"})

    assert {:ok, %{"site_keys" => 1}, _} = sync(i)

    assert values(c, ["cap.challenges"], @day, group_by: ["site_key"]) == %{
             %{"site_key" => @key} => 155.0
           }

    # nothing to compare with yet
    assert values(c, ["cap.country"], @all) == %{}

    geo = fn de ->
      Fake.put(
        c.fake,
        "/server/keys/#{@key}/geo-stats",
        {200, %{countries: [%{code: "DE", count: de}]}}
      )
    end

    geo.(9030)
    assert {:ok, _, _} = sync(i)
    assert {:ok, _, _} = sync(i)

    assert values(c, ["cap.country"], @all, group_by: ["country"]) == %{
             %{"country" => "DE"} => 30.0
           }

    # the next day starts from the last count of this one
    geo.(9050)
    assert {:ok, _, _} = sync(i, DateTime.add(@now, 1, :day))

    assert {:ok, [%{points: [{_, 30.0}, {_, 20.0}]}]} =
             Aggregates.query(
               c.env,
               ["cap.country"],
               {elem(@day, 0), ~U[2026-12-24 00:00:00.000Z]},
               interval: "day"
             )
  end

  test "a backfill adds days before the import and leaves days held in hours", c do
    i = shared(c, %{"backfill" => "none"})
    assert {:ok, _, _} = sync(i)
    assert %{"cap.challenges" => 375.0} = values(c, ["cap.challenges"], @all)

    args = %{kind: :backfill, params: %{"from" => "2026-12-20T00:00:00Z", "to" => nil}}
    assert {:ok, %{"rows" => 4}, _} = sync(i, @now, args)
    assert %{"cap.challenges" => 775.0} = values(c, ["cap.challenges"], @all)
  end

  test "settings and capd's refusals say what to fix", c do
    bad = fn config, creds ->
      attrs = %{kind: "cap", name: "bad", config: config, credentials: creds}

      {:error, %Ket.Error{code: :invalid_input, message: m}} =
        Integrations.create(c.target, attrs, "t")

      m
    end

    assert bad.(%{}, %{}) =~ "set a share link or an API key"

    assert bad.(%{}, %{"share_link" => "https://cap.example.com/dashboard"}) =~
             "a share link looks like"

    assert bad.(%{}, %{"api_key" => "k"}) =~ "url"

    # a secret ref stands for the link
    assert install(c, %{}, %{"share_link" => "https://ket-secret.invalid/CAP_LINK"}, "ref")

    gone =
      install(
        c,
        %{},
        %{"share_link" => "#{c.fake.url}/share/#{String.duplicate("x", 32)}"},
        "gone"
      )

    assert {:error, "share link: Cap does not know it (HTTP 404)" <> _} = sync(gone)

    key = install(c, %{"url" => c.fake.url}, %{"api_key" => "wrong"}, "key")
    assert {:error, "Cap refused the API key" <> _} = sync(key)

    typo =
      install(c, %{"url" => c.fake.url, "site_keys" => ["nope"]}, %{"api_key" => "good"}, "typo")

    assert {:error, "the API key does not see site key nope"} = sync(typo)
  end

  test "the minute tick polls when due and an old import is degraded", c do
    i = shared(c)
    now = System.system_time(:millisecond)
    assert Integrations.start_due_pulls(now) == 1
    # one run at a time
    assert Integrations.start_due_pulls(now) == 0
    Repo.delete_all(Run)

    Integrations.save_cursor(i.id, %{"pulled_at" => now - 60_000})
    assert Integrations.start_due_pulls(now) == 0
    Integrations.save_cursor(i.id, %{"pulled_at" => now - 1_000_000})

    assert %{status: :degraded, last_error: "the last import is" <> _} =
             Integrations.check(Repo.get!(Integration, i.id))
  end

  test "one revoked link or missing site key degrades the install, the others go on; none left is failing",
       c do
    good = "#{c.fake.url}/share/#{Fake.token()}"
    gone = "#{c.fake.url}/share/#{String.duplicate("x", 32)}"
    i = install(c, %{}, %{"share_link" => "#{gone}, #{good}"})
    check = fn -> Integrations.check(Repo.get!(Integration, i.id)) end

    for _ <- 1..3, do: assert(%{status: :degraded, failures: 0} = check.())
    assert check.().last_error =~ "share link 1: Cap does not know it (HTTP 404)"
    assert Integrations.start_due_pulls() == 1

    path = "/share/#{Fake.token()}"
    Fake.put(c.fake, path, {404, %{success: false}})
    assert %{status: :failing} = Enum.reduce(1..3, nil, fn _, _ -> check.() end)

    # back in part: the alert on integration.failing ends
    Fake.put(c.fake, path, {200, Fake.fixture("cap/share_today.json")})
    assert %{status: :degraded} = check.()

    assert Enum.any?(
             Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Dispatch),
             &(&1.args["type"] == "integration.recovered")
           )

    keys =
      install(
        c,
        %{"url" => c.fake.url, "site_keys" => [@key, "nope"]},
        %{"api_key" => "good"},
        "keys"
      )

    missing = "the API key does not see site key nope"
    assert {:ok, %{"site_keys" => 1, "errors" => [^missing]}, _} = sync(keys)

    assert %{status: :degraded, last_error: ^missing <> _} =
             Integrations.check(Repo.get!(Integration, keys.id))

    # a refused API key does not stop the share link
    both =
      install(
        c,
        %{"url" => c.fake.url},
        %{"api_key" => "wrong", "share_link" => good},
        "both"
      )

    assert {:ok, %{"site_keys" => 1, "errors" => ["Cap refused the API key" <> _]}, _} =
             sync(both)
  end

  test "cap.verify: accepted once, refused, expired, unavailable, not ours", c do
    install(c, %{"url" => c.fake.url, "verify_timeout_ms" => 100}, %{"secret" => "s3cret"})

    verify = fn token, name ->
      Ops.run("cap.verify", c.admin, %{env_id: c.env, integration: name, token: token})
    end

    assert {:ok,
            %{success: true, action: "signup", risk_flags: ["datacenter"], unavailable: false}} =
             verify.("#{@key}:1:ok", "cap")

    assert {:ok, %{success: false, error: "Token not found"}} = verify.("#{@key}:1:ok", "cap")
    assert {:ok, %{success: false, error: "Token expired"}} = verify.("#{@key}:2:old", "cap")
    assert {:ok, %{success: false, unavailable: true}} = verify.("#{@key}:3:slow", "cap")

    n = length(Fake.log(c.fake))
    assert {:ok, %{success: false, unavailable: false}} = verify.("../server/keys", "cap")
    assert length(Fake.log(c.fake)) == n

    # a secret per site key: another key's token is a setup mistake, not a failed check
    install(c, %{"url" => c.fake.url}, %{"secret" => "#{@key}=s3cret, 77aa10ce9f2b=other"}, "two")
    assert {:ok, %{success: true}} = verify.("#{@key}:4:ok", "two")

    assert {:ok, %{success: false, error: "Invalid site key or secret"}} =
             verify.("77aa10ce9f2b:1:ok", "two")

    assert {:error,
            %Ket.Error{code: :invalid_input, message: "the integration has no secret" <> _}} =
             verify.("abc:1:ok", "two")

    {:ok, _, _} =
      Integrations.create(c.target, %{kind: "alertmanager_receiver", name: "am"}, "test")

    assert {:error, %Ket.Error{code: :invalid_input, message: m}} = verify.("#{@key}:1:ok", "am")
    assert m =~ "not cap"
  end

  test "webhooks: events poll early, advisories and attacks open incidents, attacks end by themselves",
       c do
    i = shared(c)

    post = fn body ->
      :ok =
        Integrations.perform_receive(%{
          "int" => i.id,
          "env" => nil,
          "headers" => %{},
          "body_b64" => Base.encode64(body),
          "received_at" => nil,
          "verified" => true
        })
    end

    post.(Fake.fixture("cap/webhook_event.json"))
    post.(Fake.fixture("cap/webhook_event.json"))
    assert [%Run{status: :running, params: %{"event" => true}}] = jobs()

    test_body =
      "cap/webhook_security.json" |> Fake.fixture() |> Jason.decode!() |> Map.put("test", true)

    post.(Jason.encode!(test_body))
    assert Repo.all(Incident) == []

    post.(Fake.fixture("cap/webhook_security.json"))
    post.(Fake.fixture("cap/webhook_attack.json"))

    assert [attack, advisory] = Repo.all(from i in Incident, order_by: [desc: i.severity])
    assert %{source: "cap", severity: "warning", title: "Cap: attack on accounts"} = attack
    # neither the account nor its address
    refute Jason.encode!(attack.labels) =~ "user@example.com"
    refute Jason.encode!(attack.labels) =~ "198.51.100.7"
    assert %{severity: "critical", summary: "Rate limit bypass"} = advisory
    assert advisory.labels["fixedIn"] == "4.1.5"

    old = DateTime.add(DateTime.utc_now(), -3600)
    Repo.update_all(Incident, set: [last_eval_at: old])
    Integrations.check(Repo.get!(Integration, i.id))
    assert Repo.get!(Incident, attack.id).state == :resolved
    assert Repo.get!(Incident, advisory.id).state == :firing
  end

  test "imported_metrics.query and the alert metrics read the same numbers", c do
    i = shared(c)
    assert {:ok, _, _} = sync(i)

    q = fn extra ->
      Ops.run(
        "imported_metrics.query",
        c.admin,
        Map.merge(
          %{
            env_id: c.env,
            metrics: ["cap.challenges", "cap.failed_ratio"],
            date_range: %{from: "2026-12-21", to: "2026-12-22"}
          },
          extra
        )
      )
    end

    assert {:ok, %{series: [%{value: 375.0, points: []}, %{unit: "ratio", value: ratio}]}} =
             q.(%{})

    assert_in_delta ratio, 41 / 375, 1.0e-9

    assert {:ok,
            %{series: [%{points: [[_, 220.0], [_, 155.0]]}, _], names: names, truncated: false}} =
             q.(%{
               interval: "day",
               group_by: ["site_key", "integration"],
               filters: %{integration: ["cap"]}
             })

    assert Map.values(names["site_key"]) == ["Sign-up form"]
    assert names["integration"][i.id] == "cap"

    assert {:ok, %{series: [_], truncated: true}} =
             q.(%{metrics: ["cap.country"], group_by: ["country"], limit: 1})

    assert {:error, %Ket.Error{code: :invalid_input}} = q.(%{date_range: %{from: "2020-01-01"}})

    rule = %Rule{
      org_id: c.org,
      project_id: c.project,
      env_id: c.env,
      kind: :threshold,
      metric: "import.cap.failed_ratio",
      window_s: 3600,
      op: ">",
      threshold: 0.1
    }

    envs = [%{id: c.env, project_id: c.project}]
    # 10:20 minus an hour is 09:20: the buckets of 09:00 and 10:00, 10 of 55 failed
    assert {:ok, [{%{}, v}]} = Metrics.values(rule, envs, @now)
    assert_in_delta v, 10 / 55, 1.0e-9

    # in an org rule, per install, with a glob
    org = %{
      rule
      | metric: "import.value",
        project_id: nil,
        env_id: nil,
        filters: %{"metric" => "cap.failed", "integration" => "c*"},
        group_by: ["integration"]
    }

    assert Metrics.values(org, envs, @now) ==
             {:ok, [{%{"env" => c.env, "integration" => "cap"}, 10.0}]}

    none = %{org | filters: %{"metric" => "cap.failed", "integration" => "x*"}}
    assert Metrics.values(none, envs, @now) == {:ok, []}

    {:ok, m} = Metrics.fetch("import.value")
    assert {:error, "import.value needs filter metric" <> _} = Imported.validate(m, %{})
    assert AlertRules.settle_external(i.id, fn _ -> true end) == []
  end
end
