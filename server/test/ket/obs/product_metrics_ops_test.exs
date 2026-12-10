defmodule Ket.Obs.ProductMetricsOpsTest do
  # #406 (21 §5.4): the product_metrics.* Ops (CRUD, validation, the env series cap, sources, values with PII
  # masking), the scrape at GET /obs/v1/metrics in the text exposition format 0.0.4 and OpenMetrics 1.0 (both parsed
  # by the strict parsers below; a scrape never queries the analytics backend) and the OTLP push of the
  # ket_product_metrics signal to a fake collector in cumulative and delta temporality. The app env, the named
  # collector and the node's key cache are global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Integrations.Kinds.Otlp
  alias Ket.Keys
  alias Ket.Obs.{ProductMetric, ProductMetrics}
  alias Ket.Obs.ProductMetrics.Exposition
  alias Ket.Ops
  alias Ket.Otel.Decode
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.ConnectorsFixture
  alias Ket.Trace
  alias KetWeb.PathDispatch

  defmodule Collector do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 20_000_000)

      body =
        if get_req_header(conn, "content-encoding") == ["gzip"],
          do: :zlib.gunzip(body),
          else: body

      [ctype] = get_req_header(conn, "content-type")
      format = if ctype == "application/json", do: :json, else: :proto
      {:ok, msg} = Decode.decode(:metrics, format, body)
      send(:persistent_term.get({__MODULE__, :pid}), {:otlp, conn.request_path, format, msg})
      send_resp(conn, 200, "")
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: viewer.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: c.project, member_id: viewer.id, role: "viewer"})
    viewer = %Ket.Actor{kind: :member, id: viewer.id, org_id: c.org}
    Map.put(c, :viewer, viewer)
  end

  defp op(c, name, input, actor \\ nil),
    do: Ops.run(name, actor || c.admin, Map.put(input, "env_id", c.env))

  defp create!(c, input) do
    {:ok, m} = op(c, "product_metrics.create", input)
    m
  end

  # a metric with a computed state, without the analytics backend
  defp with_state!(id, series, extra \\ %{}) do
    ProductMetric
    |> Repo.get!(id)
    |> Ecto.Changeset.change(
      Map.merge(
        %{
          state: %{"series" => series},
          computed_at: ~U[2026-12-09 10:00:00.000000Z],
          reset_at: ~U[2026-12-01 10:00:00.000000Z],
          series_count: length(series)
        },
        extra
      )
    )
    |> Repo.update!()
  end

  describe "Ops" do
    test "create, get by id and name, list, update (a definition change resets), delete", c do
      m =
        create!(c, %{
          "name" => "signups",
          "source" => "events",
          "measure" => "count",
          "params" => %{"event" => "signup"},
          "labels" => ["platform"],
          "max_series" => 100
        })

      assert %{kind: "counter", family: "ket_signups", estimate: 101, interval_s: 60, store: true} =
               m

      assert {:ok, %{id: id}} = op(c, "product_metrics.get", %{"id" => "signups"})
      assert id == m.id
      assert {:ok, %{name: "signups"}} = op(c, "product_metrics.get", %{"id" => m.id})

      create!(c, %{"name" => "ai_latency", "source" => "ai", "measure" => "latency"})
      {:ok, p1} = op(c, "product_metrics.list", %{"limit" => 1})

      assert [%{name: "ai_latency", kind: "histogram", family: "ket_ai_latency_milliseconds"}] =
               p1.metrics

      {:ok, p2} = op(c, "product_metrics.list", %{"limit" => 1, "after" => p1.next})
      assert [%{name: "signups"}] = p2.metrics

      with_state!(m.id, [%{"labels" => %{"platform" => "ios"}, "value" => 3}], %{dropped_total: 4})

      assert {:ok, %{description: "Daily", dropped_total: 4}} =
               op(c, "product_metrics.update", %{"id" => m.id, "description" => "Daily"})

      assert {:ok,
              %{
                dropped_total: 0,
                series_count: 0,
                computed_at: nil,
                measure: "unique_users",
                kind: "gauge"
              }} =
               op(c, "product_metrics.update", %{"id" => m.id, "measure" => "unique_users"})

      assert {:ok, %{id: ^id}} = op(c, "product_metrics.delete", %{"id" => "signups"})
      assert {:error, %{code: :not_found}} = op(c, "product_metrics.get", %{"id" => id})
    end

    test "validation", c do
      bad = [
        %{"name" => "Bad", "source" => "events", "measure" => "count"},
        %{"name" => "x_total", "source" => "events", "measure" => "count"},
        %{"name" => "x", "source" => "events", "measure" => "nope"},
        %{"name" => "x", "source" => "events", "measure" => "count", "kind" => "gauge"},
        %{"name" => "x", "source" => "events", "measure" => "sum"},
        %{"name" => "x", "source" => "events", "measure" => "count", "labels" => ["model"]},
        %{"name" => "x", "source" => "ai", "measure" => "requests", "labels" => ["prop.plan"]},
        %{
          "name" => "x",
          "source" => "ai",
          "measure" => "requests",
          "params" => %{"event" => "a"}
        },
        %{
          "name" => "x",
          "source" => "ai",
          "measure" => "requests",
          "params" => %{"window_s" => 600}
        },
        %{
          "name" => "x",
          "source" => "ai",
          "measure" => "latency",
          "params" => %{"buckets" => [5, 1]}
        },
        %{
          "name" => "x",
          "source" => "ai",
          "measure" => "requests",
          "params" => %{"filters" => %{"route" => "/"}}
        },
        %{
          "name" => "x",
          "source" => "insight",
          "measure" => "value",
          "params" => %{"insight_id" => "nope"}
        }
      ]

      for input <- bad do
        assert {:error, %{code: code}} = op(c, "product_metrics.create", input)
        assert code in [:invalid_input], inspect(input)
      end

      create!(c, %{"name" => "dup", "source" => "events", "measure" => "count"})

      assert {:error, %{code: :conflict}} =
               op(c, "product_metrics.create", %{
                 "name" => "dup",
                 "source" => "ai",
                 "measure" => "errors"
               })

      assert {:error, %{code: :forbidden}} =
               op(
                 c,
                 "product_metrics.create",
                 %{"name" => "v", "source" => "ai", "measure" => "errors"},
                 c.viewer
               )
    end

    test "the env series cap refuses enabling a metric that would cross it", c do
      {:ok, _} = op(c, "obs_api.settings_update", %{"product_series" => 30})

      create!(c, %{
        "name" => "a",
        "source" => "ai",
        "measure" => "requests",
        "labels" => ["model"],
        "max_series" => 19
      })

      assert {:error,
              %{code: :invalid_input, details: %{estimate: 21, env_series: 20, env_cap: 30}}} =
               op(c, "product_metrics.create", %{
                 "name" => "b",
                 "source" => "ai",
                 "measure" => "errors",
                 "labels" => ["model"],
                 "max_series" => 20
               })

      # disabled it counts nothing; a metric without labels is one series
      create!(c, %{
        "name" => "b",
        "source" => "ai",
        "measure" => "errors",
        "labels" => ["model"],
        "max_series" => 20,
        "enabled" => false
      })

      assert {:error, %{code: :invalid_input}} =
               op(c, "product_metrics.update", %{"id" => "b", "enabled" => true})

      create!(c, %{"name" => "c", "source" => "ai", "measure" => "cost"})
    end

    test "sources lists the catalog", c do
      {:ok, %{sources: sources}} = op(c, "product_metrics.sources", %{})
      keys = Enum.map(sources, & &1.key)
      assert keys == ~w(events insight ai flags crashes feedback revenue scripts requests users)
      events = Enum.find(sources, &(&1.key == "events"))
      assert events.property_labels

      assert %{kind: "histogram", requires: ["property"]} =
               Enum.find(events.measures, &(&1.key == "histogram"))
    end

    test "values: the current series, PII-tagged property labels masked without pii:read", c do
      {:ok, _} =
        Ops.run("events.update_property", c.admin, %{
          "project_id" => c.project,
          "key" => "email",
          "pii" => "hash"
        })

      m =
        create!(c, %{
          "name" => "by_email",
          "source" => "events",
          "measure" => "count",
          "labels" => ["prop.email"]
        })

      with_state!(m.id, [
        %{"labels" => %{"prop.email" => "a@x.io"}, "value" => 2},
        %{"labels" => %{"prop.email" => "b@x.io"}, "value" => 3}
      ])

      {:ok, %{metrics: [admin]}} = op(c, "product_metrics.values", %{})
      assert length(admin.series) == 2

      {:ok, %{metrics: [view]}} =
        op(c, "product_metrics.values", %{"name" => "by_email"}, c.viewer)

      assert view.series == [%{labels: %{"prop.email" => "[masked]"}, value: 5.0}]
    end
  end

  describe "scrape" do
    setup c do
      m =
        create!(c, %{
          "name" => "signups",
          "source" => "events",
          "measure" => "count",
          "labels" => ["platform"],
          "description" => "Sign-ups\nper \"platform\""
        })

      with_state!(
        m.id,
        [
          %{"labels" => %{"platform" => "ios"}, "value" => 3},
          %{"labels" => %{"platform" => "a\\b\"c"}, "value" => 1.5}
        ],
        %{dropped_total: 2}
      )

      h =
        create!(c, %{
          "name" => "ai_latency",
          "source" => "ai",
          "measure" => "latency",
          "labels" => ["model"],
          "params" => %{"buckets" => [100, 1000]}
        })

      with_state!(h.id, [
        %{"labels" => %{"model" => "gpt-5"}, "count" => 3, "sum" => 3920, "buckets" => [0, 2]}
      ])

      g = create!(c, %{"name" => "nps", "source" => "feedback", "measure" => "nps"})
      with_state!(g.id, [%{"labels" => %{}, "value" => 33.5}])

      {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "sk"})
      %{sk: sk}
    end

    defp scrape(c, headers \\ []) do
      [{"authorization", "Bearer " <> c.sk} | headers]
      |> Enum.reduce(conn(:get, "/obs/v1/metrics"), fn {k, v}, conn ->
        put_req_header(conn, k, v)
      end)
      |> PathDispatch.call(PathDispatch.init([]))
    end

    test "text exposition 0.0.4", c do
      conn = scrape(c)
      assert conn.status == 200, conn.resp_body
      assert get_resp_header(conn, "content-type") == ["text/plain; version=0.0.4; charset=utf-8"]
      fams = parse!(conn.resp_body, :text)

      assert %{type: "counter", help: "Sign-ups\\nper \"platform\"", samples: s} =
               fams["ket_signups_total"]

      assert {"ket_signups_total", %{"platform" => "ios"}, 3.0} in s
      assert {"ket_signups_total", %{"platform" => "a\\b\"c"}, 1.5} in s
      assert %{type: "gauge", samples: [_, _]} = fams["ket_signups_created"]

      assert %{type: "histogram", samples: h} = fams["ket_ai_latency_milliseconds"]

      assert {"ket_ai_latency_milliseconds_bucket", %{"model" => "gpt-5", "le" => "100.0"}, 0.0} in h

      assert {"ket_ai_latency_milliseconds_bucket", %{"model" => "gpt-5", "le" => "+Inf"}, 3.0} in h

      assert {"ket_ai_latency_milliseconds_sum", %{"model" => "gpt-5"}, 3920.0} in h

      assert %{type: "gauge", samples: [{"ket_nps", %{}, 33.5}]} = fams["ket_nps"]

      assert {"ket_product_metric_series_dropped_total", %{"metric" => "signups"}, 2.0} in fams[
               "ket_product_metric_series_dropped_total"
             ].samples
    end

    test "OpenMetrics 1.0", c do
      conn =
        scrape(c, [{"accept", "application/openmetrics-text; version=1.0.0,text/plain;q=0.5"}])

      assert conn.status == 200

      assert ["application/openmetrics-text; version=1.0.0; charset=utf-8"] =
               get_resp_header(conn, "content-type")

      assert String.ends_with?(conn.resp_body, "# EOF\n")
      fams = parse!(conn.resp_body, :openmetrics)

      assert %{type: "counter", samples: s} = fams["ket_signups"]
      assert {"ket_signups_total", %{"platform" => "ios"}, 3.0} in s

      assert Enum.any?(
               s,
               &match?({"ket_signups_created", %{"platform" => "ios"}, t} when t > 1.7e9, &1)
             )

      assert %{type: "histogram"} = fams["ket_ai_latency_milliseconds"]
      assert %{type: "counter"} = fams["ket_product_metric_series_dropped"]
    end

    test "the metrics switch, the obs surface and a scrape never queries the analytics backend",
         c do
      Trace.start(trace_id: :crypto.strong_rand_bytes(16), request_id: "req_t")
      {:ok, %{metrics: ms}} = op(c, "product_metrics.values", %{})
      _ = Exposition.render(ms, :text)
      trace = Trace.finish()
      refute Enum.any?(trace.spans, &(&1.name == "analytics.query"))

      {:ok, _} = op(c, "obs_api.settings_update", %{"metrics" => false})
      assert scrape(c).status == 403

      {:ok, _} = op(c, "obs_api.settings_update", %{"metrics" => true})

      {:ok, rest_only, _} =
        Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "rest", surfaces: ["rest"]})

      assert scrape(%{c | sk: rest_only}).status == 401
    end
  end

  describe "OTLP push" do
    setup c do
      bandit =
        start_supervised!({Bandit, plug: Collector, port: 0, ip: :loopback, startup_log: false})

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      :persistent_term.put({Collector, :pid}, self())
      Application.put_env(:ket, Otlp, allow_hosts: ["127.0.0.1"])

      on_exit(fn ->
        Application.delete_env(:ket, Otlp)
        :persistent_term.erase({Collector, :pid})
      end)

      for {name, config} <- [
            {"cumulative", %{"signals" => ["ket_product_metrics"]}},
            {"delta",
             %{
               "signals" => ["ket_product_metrics"],
               "metrics_temporality" => "delta",
               "protocol" => "http/json",
               "compression" => "none"
             }},
            {"spans-only", %{"signals" => ["script_spans"]}}
          ] do
        {:ok, _} =
          Ops.run("integrations.create", c.admin, %{
            org_id: c.org,
            project_id: c.project,
            kind: "otlp",
            name: name,
            config: Map.put(config, "endpoint", "http://127.0.0.1:#{port}/otlp")
          })
      end

      :ok
    end

    test "cumulative (protobuf) and delta (JSON) per install; others get nothing", c do
      m =
        create!(c, %{
          "name" => "signups",
          "source" => "events",
          "measure" => "count",
          "labels" => ["platform"]
        })

      m = with_state!(m.id, [%{"labels" => %{"platform" => "ios"}, "value" => 7}])

      prev = %{
        series: [%{labels: %{"platform" => "ios"}, value: 5.0}],
        at: ~U[2026-12-09 09:59:00.000000Z]
      }

      :ok = ProductMetrics.push(c.env, [{m, prev}], ~U[2026-12-09 10:00:00Z])

      assert_received {:otlp, "/otlp/v1/metrics", :proto, cum}
      [%{scope_metrics: [%{metrics: [metric]}]}] = cum.resource_metrics
      assert metric.name == "ket_signups"
      {:sum, sum} = metric.data

      assert sum.aggregation_temporality == :AGGREGATION_TEMPORALITY_CUMULATIVE and
               sum.is_monotonic

      [p] = sum.data_points
      assert p.value == {:as_double, 7.0}
      assert p.start_time_unix_nano == DateTime.to_unix(~U[2026-12-01 10:00:00Z], :nanosecond)

      assert_received {:otlp, "/otlp/v1/metrics", :json, delta}
      [%{"scopeMetrics" => [%{"metrics" => [jm]}]}] = delta["resourceMetrics"]
      assert jm["sum"]["aggregationTemporality"] == 1
      [jp] = jm["sum"]["dataPoints"]
      assert jp["asDouble"] == 2.0
      assert jp["startTimeUnixNano"] == Integer.to_string(DateTime.to_unix(prev.at, :nanosecond))
      refute_received {:otlp, _, _, _}
    end

    test "histograms carry per-bucket counts and the bounds", c do
      h =
        create!(c, %{
          "name" => "lat",
          "source" => "ai",
          "measure" => "latency",
          "params" => %{"buckets" => [100, 1000]}
        })

      h =
        with_state!(h.id, [%{"labels" => %{}, "count" => 3, "sum" => 3920, "buckets" => [1, 2]}])

      req = ProductMetrics.otlp([{h, nil}], "ket", "cumulative", ~U[2026-12-09 10:00:00Z])
      [%{"scopeMetrics" => [%{"metrics" => [m]}]}] = req["resourceMetrics"]
      [p] = m["histogram"]["dataPoints"]
      assert p["bucketCounts"] == ["1", "1", "1"]
      assert p["explicitBounds"] == [100.0, 1000.0]
      assert p["count"] == "3"
    end
  end

  # --- strict exposition parsers ----------------------------------------------------------------------------------

  @name ~r/\A[a-zA-Z_:][a-zA-Z0-9_:]*\z/
  @sample ~r/\A([a-zA-Z_:][a-zA-Z0-9_:]*)(\{(.*)\})? (\S+)\z/

  # families by their TYPE name: %{type, help, samples: [{name, labels, value}]}; raises on anything malformed
  defp parse!(body, format) do
    lines = String.split(body, "\n")
    {lines, ""} = {Enum.drop(lines, -1), List.last(lines)}

    if format == :openmetrics, do: assert(List.last(lines) == "# EOF")
    lines = if format == :openmetrics, do: Enum.drop(lines, -1), else: lines

    {fams, _cur} = Enum.reduce(lines, {%{}, nil}, &parse_line(&1, &2, format))

    for {name, f} <- fams do
      assert f.type, "#{name} has no TYPE"
      if f.type == "histogram", do: check_histogram!(f.samples)
    end

    fams
  end

  defp parse_line("# TYPE " <> rest, {fams, _cur}, _format) do
    [name, type] = String.split(rest, " ")
    assert name =~ @name and type in ~w(counter gauge histogram)
    refute fams[name][:type], "TYPE #{name} twice"

    {Map.update(fams, name, %{type: type, help: nil, samples: []}, &Map.put(&1, :type, type)),
     name}
  end

  defp parse_line("# HELP " <> rest, {fams, _cur}, _format) do
    [name, help] = String.split(rest, " ", parts: 2)

    {Map.update(fams, name, %{type: nil, help: help, samples: []}, &Map.put(&1, :help, help)),
     name}
  end

  defp parse_line(line, {fams, cur}, format) do
    [_, name, _, labels, value] = Regex.run(@sample, line) || flunk("bad sample: #{line}")

    assert family_of(name, cur, fams[cur].type, format) == cur,
           "#{name} outside its family #{cur}"

    s = {name, labels(labels), value(value)}

    refute Enum.any?(fams[cur].samples, &(elem(&1, 0) == name and elem(&1, 1) == elem(s, 1))),
           "dup #{line}"

    {Map.update!(fams, cur, &%{&1 | samples: &1.samples ++ [s]}), cur}
  end

  defp family_of(name, cur, "histogram", _format) do
    if Enum.any?(~w(_bucket _sum _count _created), &(name == cur <> &1)), do: cur, else: name
  end

  defp family_of(name, cur, "counter", :openmetrics) do
    if name in [cur <> "_total", cur <> "_created"], do: cur, else: name
  end

  defp family_of(name, _cur, _type, _format), do: name

  defp labels(""), do: %{}

  defp labels(s) do
    ~r/([a-zA-Z_][a-zA-Z0-9_]*)="((?:[^"\\]|\\.)*)"(,|\z)/
    |> Regex.scan(s)
    |> tap(fn ms -> assert Enum.map_join(ms, "", &hd/1) == s, "bad labels: #{s}" end)
    |> Map.new(fn [_, k, v, _] ->
      {k,
       v
       |> String.replace("\\n", "\n")
       |> String.replace("\\\"", "\"")
       |> String.replace("\\\\", "\\")}
    end)
  end

  defp value("+Inf"), do: :inf

  defp value(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> flunk("bad value #{v}")
    end
  end

  defp check_histogram!(samples) do
    for {_name, labels, _v} <- samples, Map.has_key?(labels, "le"), reduce: %{} do
      acc -> Map.update(acc, Map.delete(labels, "le"), [labels["le"]], &(&1 ++ [labels["le"]]))
    end
    |> Enum.each(fn {_set, les} -> assert List.last(les) == "+Inf" end)
  end
end
