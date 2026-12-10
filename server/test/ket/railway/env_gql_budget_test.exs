defmodule Ket.Railway.EnvGqlBudgetTest do
  # Railway detection and adaptations, the GraphQL builder and schema guard, the API budget (27 §4, §7.3, §25)
  use ExUnit.Case, async: true

  alias Ket.Config
  alias Ket.Railway.{Budget, Env, GQL, Queries}

  @fixtures Path.expand("../../fixtures/railway/env", __DIR__)

  defp env(name), do: Jason.decode!(File.read!(Path.join(@fixtures, "#{name}.json")))

  describe "detection" do
    test "a new environment: ids, names, replica, deploy settings and git facts" do
      rw = Env.read(env("new"))

      assert rw.project_id == "8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10"
      assert rw.service_name == "ket"
      assert rw.region == "europe-west4-drams3a"
      assert rw.replica_id == "0f1e2d3c-4b5a-4968-8776-655443322110"
      assert rw.private_domain == "ket.railway.internal"
      assert rw.draining_seconds == 30
      assert rw.port == 8080
      assert rw.tracing == false

      assert rw.git == %{
               commit_sha: "3f2a1c9e8d7b6a5f4e3d2c1b0a9f8e7d6c5b4a39",
               branch: "main",
               repo_owner: "acme",
               repo_name: "ket-deploy",
               author: "dana"
             }
    end

    test "a legacy environment (image deploy, volume, no replica variables)" do
      rw = Env.read(env("legacy"))
      assert rw.service_id == "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
      assert rw.volume_mount_path == "/var/lib/ket"
      assert rw.replica_id == nil and rw.region == nil and rw.git == nil
    end

    test "tracing on: OTEL_* points at Railway's receiver" do
      rw = Env.read(env("tracing"))
      assert rw.tracing
      assert rw.otlp_endpoint == "http://otel.railway.internal:4318"
    end

    test "not Railway, and KET_RAILWAY=off" do
      assert Env.read(env("none")) == nil
      assert Env.read(Map.put(env("new"), "KET_RAILWAY", "off")) == nil
      assert Env.read(Map.put(env("new"), "KET_RAILWAY", " OFF ")) == nil
      refute Env.railway_host?("http://collector:4318")
      refute Env.railway_host?("https://notrailway.app")
    end

    test "KET_RAILWAY parses auto and off only" do
      assert {:ok, c} = Config.from_env(%{"KET_RAILWAY" => "off"})
      assert c[:railway] == :off
      assert {:ok, c} = Config.from_env(%{})
      assert c[:railway] == :auto
      assert c[:railway_api_url] == "https://backboard.railway.com/graphql/v2"

      assert {:error, "KET_RAILWAY: expected auto or off" <> _} =
               Config.from_env(%{"KET_RAILWAY" => "on"})

      assert Config.redact(railway_token: "secret-token")[:railway_token] == "[REDACTED]"
    end
  end

  describe "adaptations" do
    test "PORT becomes the public port unless KET_HTTP_PORT is set" do
      e = env("legacy")
      {adapted, done} = Env.adapt(e, Env.read(e))
      assert adapted["KET_HTTP_PORT"] == "3000"
      assert [%{key: "http_port"}] = done
      assert {:ok, c} = Config.from_env(adapted)
      assert c[:http_port] == 3000

      e = Map.put(e, "KET_HTTP_PORT", "9000")
      assert {%{"KET_HTTP_PORT" => "9000"}, []} = Env.adapt(e, Env.read(e))
      assert Env.adapt(env("none"), nil) == {env("none"), []}
    end

    test "Railway tracing sends Ket's own traces to its receiver unless an endpoint is set" do
      e = env("tracing")
      {adapted, done} = Env.adapt(e, Env.read(e))
      assert adapted["KET_TELEMETRY_OTLP_ENDPOINT"] == "http://otel.railway.internal:4318"
      assert Enum.map(done, & &1.key) == ["telemetry_otlp"]

      e = Map.put(e, "KET_TELEMETRY_OTLP_ENDPOINT", "https://otlp.example.com")

      assert {%{"KET_TELEMETRY_OTLP_ENDPOINT" => "https://otlp.example.com"}, []} =
               Env.adapt(e, Env.read(e))
    end

    test "the cluster strategy: railway, none on single-node backends, or what is configured" do
      rw = Env.read(env("new"))
      pg = [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse]

      keys = fn boot, e -> Enum.map(Env.boot_adaptations(rw, e, boot), & &1.key) end
      assert keys.(pg, %{}) == ~w(bind trusted_proxies public_health cluster_strategy)
      assert %{effective: "railway", configured: nil} = Env.strategy(%{}, pg)

      assert %{effective: "none", reason: "the analytics backend is DuckDB"} =
               Env.strategy(%{}, Keyword.put(pg, :analytics_db, :duckdb))

      assert %{effective: "none", reason: "the app DB is a local SQLite file"} =
               Env.strategy(%{}, Keyword.put(pg, :app_db_url, "file:/var/lib/ket/app.db"))

      assert %{effective: "gossip", configured: "gossip"} =
               Env.strategy(%{"KET_CLUSTER_STRATEGY" => "gossip"}, pg)

      refute "cluster_strategy" in keys.(pg, %{"KET_CLUSTER_STRATEGY" => "gossip"})
      assert Env.boot_adaptations(nil, %{}, pg) == []
    end
  end

  describe "schema guard" do
    test "every operation Ket sends validates against the snapshot" do
      for {name, q} <- Queries.all() do
        assert GQL.validate(q) == :ok, "#{name}: #{inspect(GQL.validate(q))}"
        assert GQL.text(q) =~ ~r/\A(query|mutation|subscription) #{q.name}/
      end
    end

    test "the text carries variables and Ket's literals, never a string literal" do
      assert GQL.text(Queries.get(:probe_deployments)) ==
               "query KetProbeDeployments($projectId: String!, $environmentId: String!) { deployments(first: 1, " <>
                 "input: {projectId: $projectId, environmentId: $environmentId}) { edges { node { id status } } } }"

      bad = %{op: :query, name: "X", select: [{"project", [id: "abc\") { x"], ["id"]}]}
      assert_raise ArgumentError, fn -> GQL.text(bad) end
      assert_raise ArgumentError, fn -> GQL.text(%{op: :query, name: "X y", select: ["me"]}) end
    end

    test "unknown fields, bad enums, missing arguments, unused variables and leaf selections are refused" do
      q = fn vars, select -> %{op: :query, name: "KetX", vars: vars, select: select} end

      assert {:error, ["Query.nope does not exist"]} = GQL.validate(q.([], ["nope"]))
      assert {:error, ["Query.me: User needs a selection"]} = GQL.validate(q.([], ["me"]))
      assert {:error, [_]} = GQL.validate(q.([], [{"me", [], [{"id", [], ["x"]}]}]))

      assert {:error, ["Query.project: argument id is required"]} =
               GQL.validate(q.([], [{"project", [], ["id"]}]))

      assert {:error, [msg]} =
               GQL.validate(
                 q.([{"p", "String!"}], [
                   {"estimatedUsage", [projectId: {:var, "p"}, measurements: [:NOPE]],
                    ["measurement"]}
                 ])
               )

      assert msg =~ "MetricMeasurement has no value NOPE"

      assert {:error, ["$x is declared but not used"]} =
               GQL.validate(q.([{"x", "String"}], [{"me", [], ["id"]}]))

      assert {:error, [_]} =
               GQL.validate(q.([{"id", "String"}], [{"project", [id: {:var, "id"}], ["id"]}]))
    end

    test "the fingerprint of the live API equals the snapshot's until a used field drifts" do
      queries = Map.values(Queries.all())
      snapshot = GQL.fingerprint(queries)
      assert snapshot =~ ~r/\A[0-9a-f]{64}\z/
      assert "Query" in GQL.used_types(queries)
      assert GQL.fingerprint_query(["Query"]) =~ ~s|t0: __type(name: "Query")|

      live = GQL.from_introspection(Enum.map(GQL.used_types(queries), &introspected/1))
      assert GQL.fingerprint(queries, live) == snapshot

      drifted = update_in(live, ["types", "Query", "fields"], &Map.delete(&1, "projectToken"))
      refute GQL.fingerprint(queries, drifted) == snapshot
      assert "Query.projectToken:MISSING" in GQL.lines(queries, drifted)
    end
  end

  # a snapshot type back in introspection form (what the API answers)
  defp introspected(name) do
    t = GQL.schema()["types"][name]
    ref = &ref/1

    %{
      "name" => name,
      "kind" => t["kind"],
      "fields" =>
        t["fields"] &&
          for(
            {f, d} <- t["fields"],
            do: %{
              "name" => f,
              "type" => ref.(d["type"]),
              "args" => for({a, at} <- d["args"], do: %{"name" => a, "type" => ref.(at)})
            }
          ),
      "inputFields" =>
        t["inputFields"] &&
          for({f, ft} <- t["inputFields"], do: %{"name" => f, "type" => ref.(ft)}),
      "enumValues" => t["enumValues"] && for(v <- t["enumValues"], do: %{"name" => v})
    }
  end

  defp ref(t) do
    cond do
      String.ends_with?(t, "!") ->
        %{"kind" => "NON_NULL", "ofType" => ref(String.trim_trailing(t, "!"))}

      String.starts_with?(t, "[") ->
        %{"kind" => "LIST", "ofType" => ref(String.slice(t, 1..-2//1))}

      true ->
        %{"kind" => "SCALAR", "name" => t}
    end
  end

  describe "budget" do
    setup do
      %{key: Budget.key("tok-" <> Base.encode16(:crypto.strong_rand_bytes(6)))}
    end

    test "headers set the hourly budget; background calls stop at their share, on-demand ones go on",
         %{key: k} do
      now = 1_765_000_000_000
      reset = div(now, 1000) + 1800

      Budget.observe(
        k,
        [
          {"x-ratelimit-limit", "1000"},
          {"x-ratelimit-remaining", "600"},
          {"x-ratelimit-reset", "#{reset}"}
        ],
        now: now
      )

      assert %{limit: 1000, remaining: 600, reset_at: r} = Budget.state(k)
      assert r == reset * 1000
      assert :ok = Budget.acquire(k, :background, now: now)

      Budget.observe(k, [{"x-ratelimit-remaining", "500"}], now: now + 1000)
      assert {:error, :budget} = Budget.acquire(k, :background, now: now + 1000)
      assert :ok = Budget.acquire(k, :background, now: now + 1000, share: 0.6)
      assert :ok = Budget.acquire(k, :on_demand, now: now + 1000)
      # a new window once the reset has passed
      assert :ok = Budget.acquire(k, :background, now: reset * 1000 + 1)
    end

    test "a 429 pauses every call until Retry-After", %{key: k} do
      now = 1_765_000_000_000
      Budget.observe(k, [{"retry-after", "30"}], now: now, status: 429)
      assert {:error, {:paused, 30}} = Budget.acquire(k, :on_demand, now: now)
      assert {:error, {:paused, 1}} = Budget.acquire(k, :background, now: now + 29_500)
      assert :ok = Budget.acquire(k, :on_demand, now: now + 30_001)
    end

    test "the per-second bucket follows the plan of the hourly limit", %{key: k} do
      now = 1_765_000_000_000

      Budget.observe(k, [{"x-ratelimit-limit", "100"}, {"x-ratelimit-remaining", "100"}],
        now: now
      )

      assert Budget.rps(100) == 5 and Budget.rps(1000) == 10 and Budget.rps(10_000) == 50 and
               Budget.rps(nil) == 10

      for _ <- 1..5, do: assert(:ok = Budget.acquire(k, :on_demand, now: now))
      assert {:wait, ms} = Budget.acquire(k, :on_demand, now: now)
      assert ms in 1..200
      assert :ok = Budget.acquire(k, :on_demand, now: now + 1000)
    end

    test "concurrent callers never take more than the bucket holds", %{key: k} do
      now = 1_765_000_000_000
      Budget.observe(k, [{"x-ratelimit-limit", "100"}], now: now)

      oks =
        1..40
        |> Enum.map(fn _ -> Task.async(fn -> Budget.acquire(k, :on_demand, now: now) end) end)
        |> Enum.map(&Task.await/1)
        |> Enum.count(&(&1 == :ok))

      assert oks == 5
    end

    test "streams stretch from the lowest priority up, ×2 per step, at most 16×" do
      streams = [
        %{name: "instances", priority: 1, every_s: 60},
        %{name: "ket_metrics", priority: 2, every_s: 60},
        %{name: "other_metrics", priority: 3, every_s: 60},
        %{name: "volumes", priority: 4, every_s: 300},
        %{name: "http", priority: 5, every_s: 60},
        %{name: "usage", priority: 6, every_s: 3600},
        %{name: "edge", priority: 7, every_s: 60}
      ]

      # the plan's default schedule fits Hobby's 1 000 at the 50 % share
      assert {planned, false} = Budget.plan(streams, 1000)
      assert Enum.all?(planned, &(&1.stretch == 1))
      assert Budget.projected(planned) <= 500

      # Free: 50 an hour for the background
      assert {planned, true} = Budget.plan(streams, 100)
      by = Map.new(planned, &{&1.name, &1.stretch})
      assert by["edge"] == 16 and by["usage"] == 16
      assert by["instances"] <= by["ket_metrics"]
      assert Enum.all?(Map.values(by), &(&1 in [1, 2, 4, 8, 16]))
      assert Enum.map(planned, & &1.name) == Enum.map(streams, & &1.name)
      assert {_, false} = Budget.plan(streams, nil)
    end
  end
end
