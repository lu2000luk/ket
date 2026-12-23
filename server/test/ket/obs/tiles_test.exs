defmodule Ket.Obs.TilesTest do
  # #410 (21 §7): the observability dashboard tiles through Op obs.tile on every shared-suite backend: exact RED and
  # log volume on Ket's own tables, the sampled groups of a fake Tempo next to them with source "all", slowest
  # traces, the log stream, web vitals with ratings, TraceQL metrics, ${param} placeholders, config checks; and the
  # shipped templates (dashboards.templates, dashboards.create_from_template). The app env is node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Integrations, Ops, Repo, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Ingest.Rows
  alias Ket.Insights.{Dashboards, Templates}
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Obs.Tiles
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.{ConnectorsFixture, FakeObs}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    on_exit(ConnectorsFixture.allow_hosts())

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    # ten minutes ago, on a whole minute: buckets of 60 s start at from = t0 - 60 s
    t0 = div(System.os_time(:second) - 600, 60) * 60 * 1000
    target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

    f =
      FakeObs.start(
        %{
          spans: [
            span(tid(9), "f000000000000001", "web", "GET /checkout", t0 + 30, 800),
            span(tid(8), "f000000000000002", "web", "GET /home", t0 + 65_000, 20)
          ]
        },
        "tok"
      )

    on_exit(fn -> FakeObs.stop(f) end)

    {:ok, _i, _} =
      Integrations.create(
        target,
        %{
          kind: "tempo",
          name: "tempo",
          config: %{"base_url" => f.url},
          credentials: %{"bearer_token" => "tok"}
        },
        "test"
      )

    c = %{
      fx: fx,
      env: env,
      prj: prj,
      t0: t0,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }

    write!(c, :traces, [
      span(tid(1), "a000000000000001", "api", "POST /cart", t0 + 10, 300),
      span(tid(2), "a000000000000002", "api", "POST /cart", t0 + 20, 100),
      %{
        span(tid(3), "a000000000000003", "api", "GET /items", t0 + 61_000, 50)
        | "status_code" => 2
      },
      span(tid(4), "a000000000000004", "worker", "charge", t0 + 62_000, 900),
      # each vital its own zero-length trace, so the trace durations above stay the longest
      vital(tid(5), "a000000000000005", "lcp", 2100, "/pricing", t0 + 1000),
      vital(tid(6), "a000000000000006", "lcp", 3000, "/home", t0 + 1000),
      vital(tid(7), "a000000000000007", "cls", 0.3, "/pricing", t0 + 1000)
    ])

    write!(c, :logs, [
      log("api", 9, "cart saved", t0 + 1_000),
      log("api", 17, "card declined", t0 + 2_000),
      log("worker", 13, "retrying", t0 + 61_000),
      log("worker", 9, "done", t0 + 62_000)
    ])

    c
  end

  defp tid(n), do: n |> Integer.to_string() |> String.pad_leading(32, "0")

  defp span(trace, id, service, name, start_ms, dur_ms, attrs \\ %{}),
    do: %{
      "trace_id" => trace,
      "span_id" => id,
      "parent_span_id" => nil,
      "name" => name,
      "kind" => 2,
      "status_code" => 0,
      "status_message" => "",
      "service" => service,
      "start_ns" => start_ms * 1_000_000,
      "end_ns" => (start_ms + dur_ms) * 1_000_000,
      "attributes" => attrs,
      "resource" => %{},
      "events" => []
    }

  defp vital(trace, id, name, value, page, at),
    do:
      span(trace, id, "web", "web_vital." <> name, at, 0, %{
        "web_vital.value" => value,
        "url.path" => page
      })

  defp log(service, sev, body, at_ms),
    do: %{
      "time_ns" => at_ms * 1_000_000,
      "service" => service,
      "severity_number" => sev,
      "severity_text" => "",
      "body" => body,
      "attributes" => %{}
    }

  # the receiver's normalization, written into the fixture database
  defp write!(c, signal, items) do
    body = Jason.encode!(Otlp.request(Atom.to_string(signal), items))
    {:ok, msg} = Decode.decode(signal, :json, body)

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(signal, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp tile(c, type, config, extra \\ %{}),
    do:
      Ops.run(
        "obs.tile",
        c.owner,
        Map.merge(
          %{
            "env_id" => c.env.id,
            "type" => type,
            "config" => config,
            "from_ms" => c.t0 - 60_000,
            "to_ms" => c.t0 + 120_000,
            "step_s" => 60
          },
          extra
        ),
        conn: c.fx.r,
        database: c.fx.db
      )

  test "trace_stats: exact RED per bucket on Ket's data, by service", c do
    assert {:ok, out} = tile(c, "trace_stats", %{"source" => "local", "breakdown" => "service"})
    assert out.step_s == 60
    assert [%{name: "local", status: "ok"}] = out.sources

    by = Map.new(out.result["groups"], &{&1["key"], &1})
    from = c.t0 - 60_000
    # api: two traces in the t0 bucket, one failed trace in the next
    assert [[b1, 2, 0, _, _, _], [b2, 1, 1, _, _, _]] = by["api"]["points"]
    assert b1 == from + 60_000 and b2 == from + 120_000
    assert [[^b2, 1, 0, p50, _, _]] = by["worker"]["points"]
    assert_in_delta p50, 900, 50
    refute by["api"]["sampled"]

    # the web vital spans are traces too: the whole range's totals
    assert %{"count" => 7, "errors" => 1} = out.result["totals"]
    parity(out.result["totals"]["count"], :red_totals)
  end

  test "filter tiles are held to the query APIs' range limit", c do
    assert {:error, %{code: :invalid_input, message: "the range is longer than " <> _}} =
             tile(c, "trace_stats", %{"source" => "local"}, %{"from_ms" => 0})

    assert {:error, %{code: :invalid_input}} =
             tile(c, "log_volume", %{"source" => "local"}, %{"from_ms" => 0})
  end

  test "trace_stats with source all adds the fake Tempo's sampled groups", c do
    assert {:ok, out} =
             tile(c, "trace_stats", %{"service" => "${svc}"}, %{"params" => %{"svc" => ""}})

    assert Enum.map(out.sources, &{&1.name, &1.status}) == [{"local", "ok"}, {"tempo", "ok"}]

    tempo = Enum.find(out.result["groups"], &(&1["source"] == "tempo"))
    assert tempo["sampled"]
    assert tempo["points"] |> Enum.map(&Enum.at(&1, 1)) |> Enum.sum() == 2
    assert out.result["totals"]["sampled"]

    # a filled placeholder filters: only api's three traces locally
    assert {:ok, api} =
             tile(c, "trace_stats", %{"source" => "local", "service" => "${svc}"}, %{
               "params" => %{"svc" => "api"}
             })

    assert api.result["totals"]["count"] == 3
  end

  test "trace_list: slowest first across sources, and a TraceQL search", c do
    assert {:ok, out} = tile(c, "trace_list", %{"order" => "slowest", "limit" => 3})
    assert [first | _] = out.result["traces"]
    assert first["duration_ms"] == 900 and first["source"] == "local"

    durations = Enum.map(out.result["traces"], & &1["duration_ms"])
    assert durations == Enum.sort(durations, :desc)

    assert {:ok, q} =
             tile(c, "trace_list", %{"source" => "local", "traceql" => ~s({ name = "charge" })})

    assert [%{"root_name" => "charge", "source" => "local"}] = q.result["traces"]
  end

  test "trace_stats with TraceQL runs on Ket's data and lists the federated sources as skipped",
       c do
    assert {:ok, out} =
             tile(c, "trace_stats", %{
               "traceql" => ~s[{ resource.service.name = "api" } | count_over_time() by (name)]
             })

    names = out.result["series"] |> Enum.map(& &1["labels"]["name"]) |> Enum.sort()
    assert names == ["GET /items", "POST /cart"]
    assert [%{name: "local", status: "ok"}, %{name: "tempo", status: "skipped"}] = out.sources

    assert {:error, %{code: :invalid_input}} =
             tile(c, "trace_stats", %{"source" => "tempo", "traceql" => "{ }"})
  end

  test "log_volume by severity and the log stream", c do
    assert {:ok, out} = tile(c, "log_volume", %{"source" => "local", "breakdown" => "severity"})
    by = Map.new(out.result["groups"], &{&1["key"], &1["points"]})
    from = c.t0 - 60_000
    assert by["info"] == [[from + 60_000, 1], [from + 120_000, 1]]
    assert by["error"] == [[from + 60_000, 1]]
    assert by["warn"] == [[from + 120_000, 1]]

    assert {:ok, s} = tile(c, "log_stream", %{"source" => "local", "min_severity" => 13})
    assert s.result["logs"] |> Enum.map(& &1["body"]) == ["retrying", "card declined"]
    parity(Enum.sort(Map.keys(by)), :log_volume)
  end

  test "web_vitals: p75 per vital with ratings, filtered by page", c do
    assert {:ok, out} = tile(c, "web_vitals", %{})
    by = Map.new(out.result["vitals"], &{&1["name"], &1})
    assert Enum.map(out.result["vitals"], & &1["name"]) == ~w(lcp inp cls fcp ttfb)
    assert %{"count" => 2, "good" => 1, "poor" => 0} = by["lcp"]
    assert by["lcp"]["p75"] >= 2100 and by["lcp"]["p75"] <= 3000
    assert %{"count" => 1, "rating" => "poor", "poor" => 1} = by["cls"]
    assert %{"count" => 0, "p75" => nil, "rating" => nil} = by["inp"]

    assert {:ok, page} = tile(c, "web_vitals", %{"page" => "/pricing"})
    lcp = Enum.find(page.result["vitals"], &(&1["name"] == "lcp"))
    assert lcp["count"] == 1 and lcp["p75"] == 2100.0 and lcp["rating"] == "good"
  end

  test "config checks", c do
    assert {:error, %{code: :invalid_input}} = tile(c, "metric", %{})
    assert {:error, %{code: :invalid_input}} = tile(c, "trace_list", %{"limit" => 1000})
    assert {:error, %{code: :invalid_input}} = tile(c, "log_volume", %{"breakdown" => "user"})

    assert {:error, %{code: :invalid_input}} =
             tile(c, "trace_stats", %{"service" => "api", "traceql" => "{ }"})
  end

  test "templates: every one passes the dashboard checks and its queries parse", c do
    # 21 + the Railway service (#565) and Cloudflare worker (#585) boards
    assert length(Templates.list()) == 24

    for t <- Templates.list() do
      assert {:ok, d} = Templates.create(c.prj.id, t["key"], %{}, nil)
      assert length(d.tiles) == length(t["tiles"])

      for %{"config" => cfg} <- d.tiles do
        if q = cfg["traceql"], do: assert({:ok, _} = Ket.Obs.TraceQL.Parser.parse(q))
        if q = cfg["promql"], do: assert({:ok, _} = Ket.Obs.PromQL.Parser.parse(q))
      end
    end
  end

  test "dashboards.templates and dashboards.create_from_template", c do
    run = fn op, input ->
      Ops.run(op, c.owner, Map.put(input, "project_id", c.prj.id))
    end

    assert {:ok, %{templates: ts}} = run.("dashboards.templates", %{})
    assert "service_overview" in Enum.map(ts, & &1.key)

    assert {:ok, d} =
             run.("dashboards.create_from_template", %{
               "template" => "service_overview",
               "params" => %{"service" => "api"},
               "name" => "API"
             })

    assert d.name == "API" and d.variables["params"] == %{"service" => "api"}
    assert {:ok, saved} = Dashboards.get(c.prj.id, d.id)

    assert Enum.all?(
             saved.tiles,
             &(&1["type"] in ~w(trace_stats trace_list log_volume log_stream))
           )

    assert {:error, %{code: :not_found}} =
             run.("dashboards.create_from_template", %{"template" => "nope"})

    assert {:error, %{code: :invalid_input}} =
             run.("dashboards.create_from_template", %{
               "template" => "service_overview",
               "params" => %{"pod" => "x"}
             })
  end

  test "LogQL tiles and several queries in one chart", c do
    assert {:ok, %{result: %{"series" => series}}} =
             tile(
               c,
               "log_volume",
               %{
                 "logql" =>
                   ~S|sum by (service_name) (count_over_time({service_name=~"$svc"}[$__auto]))|,
                 "legend" => "{{service_name}} lines"
               },
               %{"params" => %{"svc" => ""}}
             )

    assert series |> Enum.map(& &1["legend"]) |> Enum.sort() == ["api lines", "worker lines"]

    assert {:ok, %{result: %{"logs" => [l | _] = logs}}} =
             tile(c, "log_stream", %{"logql" => ~S|{service_name="api"}|})

    assert Enum.map(logs, & &1["body"]) == ["card declined", "cart saved"]
    assert %{"service" => "api", "severity_text" => "error", "source" => "local"} = l

    assert {:ok, %{result: %{"series" => both}}} =
             tile(c, "metric", %{
               "queries" => [
                 %{
                   "lang" => "logql",
                   "query" => ~S|sum(count_over_time({service_name="api"}[$__auto]))|,
                   "legend" => "lines"
                 },
                 %{"lang" => "traceql", "query" => "{ } | count_over_time()", "legend" => "spans"}
               ]
             })

    assert Enum.map(both, & &1["legend"]) == ["lines", "spans"]

    # a query of the wrong kind says which tile takes it; one of several is named
    assert {:error, %{message: m}} = tile(c, "log_volume", %{"logql" => ~S|{service_name="api"}|})
    assert m =~ "log_stream"

    assert {:error, %{message: "query 2: " <> _}} =
             tile(c, "metric", %{
               "queries" => [
                 %{"lang" => "traceql", "query" => "{ } | rate()"},
                 %{"lang" => "promql", "query" => "up["}
               ]
             })

    assert {:error, %{code: :invalid_input}} =
             tile(c, "log_volume", %{"logql" => "x", "service" => "api"})

    assert {:ok, %{values: values}} =
             Ops.run(
               "dashboards.variable_values",
               c.owner,
               %{
                 "env_id" => c.env.id,
                 "kind" => "loki_label",
                 "label" => "service_name"
               },
               conn: c.fx.r,
               database: c.fx.db
             )

    assert Enum.map(values, & &1.value) |> Enum.sort() == ["api", "worker"]
  end

  test "placeholders and steps" do
    assert Tiles.fill(%{"service" => "${s}", "contains" => "${missing}", "limit" => 5}, %{
             "s" => "api"
           }) ==
             %{"service" => "api", "limit" => 5}

    # a param in TraceQL/PromQL text stays one string literal; filter fields keep it as is
    assert Tiles.fill(%{"promql" => ~S|up{service_name="${s}"}|, "service" => "${s}"}, %{
             "s" => ~S|a"b\c|
           }) == %{"promql" => ~S|up{service_name="a\"b\\c"}|, "service" => ~S|a"b\c|}

    # Grafana's syntax: $name, ${name:format}, [[name]], the built-ins; an empty param matches everything
    w = %{from_ms: 0, to_ms: 3_600_000, step_s: 30}
    fill = fn lang, q, vars -> Tiles.fill(%{lang => q}, vars, w)[lang] end

    assert fill.("promql", ~S|rate(x{a="$a",b=~"${b:regex}",c=~"^[[c]]$"}[$__rate_interval])|, %{
             "a" => "1",
             "b" => "x|y",
             "c" => ""
           }) == ~S'rate(x{a="1",b=~"x|y",c=~"^.*$"}[60s])'

    assert fill.("promql", ~S|x{a="$a",b!="$a"} > $__range_s + $other|, %{"a" => ""}) ==
             ~S|x{a=~".*",b!=""} > 3600 + $other|

    assert fill.("logql", ~S'{app=~"$app"} |= "$q" | json [$__auto]', %{"app" => "", "q" => ""}) ==
             ~S'{app=~".+"} |= "" | json [30s]'

    # a raw literal has no escapes: with a variable it becomes the quoted one of the same string, and stays closed
    assert fill.("promql", ~S'x{a=~`^/\w+$a`,b=`\d`,c="`$a"}', %{"a" => ~S|\.x`"|}) ==
             ~S'x{a=~"^/\\w+\\.x`\"",b=`\d`,c="`\\.x`\""}'

    assert {:ok, :logs} = Tiles.check("logql", "{a=~`.+`} |= `$a`", %{"a" => ~S|C:\x`y|})
    assert fill.("logql", "{a=~`$a`}", %{"a" => ""}) == ~S'{a=~".+"}'

    assert Tiles.Text.legend("{{ job }}/{{mode}}", %{"job" => "a"}) == "a/"
    assert Tiles.Text.legend("__auto", %{}) == nil

    assert {:ok, :series} =
             Tiles.check("logql", ~S|count_over_time({a="$x"}[$__auto])|, %{"x" => ""})

    assert {:ok, :traces} = Tiles.check("traceql", "{ status = error }", %{})

    assert {:error, %{details: %{unsupported: _}}} =
             Tiles.check("promql", "max_over_time(up[1h:1m])", %{})

    assert Tiles.step(nil, 3600) == 30
    assert Tiles.step(nil, 86_400) == 1800
    assert Tiles.step(1, 86_400) == 173
  end
end
