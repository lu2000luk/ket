defmodule Ket.GrafanaJSONTest do
  # Grafana JSON export and import (26 §19, roadmap #560): an export golden per tile kind, import goldens of self-made
  # Grafana dashboards (node_exporter style, Loki, Tempo, mixed data sources, constructs Ket lacks), and round trips:
  # an untouched import exports to the JSON it came from, a Ket export imports to the same dashboard. Pure functions.
  use ExUnit.Case, async: true

  alias Ket.Grafana.{Export, Generate, Import}
  alias Ket.Insights.Dashboards
  alias Ket.Obs.Tiles

  @dir Path.expand("../fixtures/grafana", __DIR__)
  @update System.get_env("KET_GOLDEN_UPDATE") == "1"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @krm "krm_01h455vb4pex5vsknk084sn02q"
  @ins "ins_01h455vb4pex5vsknk084sn02q"

  @ctx %{
    env_id: @env,
    datasource: :inputs,
    target_plugin: :infinity,
    base_url: "https://ket.example.com",
    monitors: %{@krm => "web-1.example"},
    metrics: %{
      "http.server.request.duration" => [
        %{prom: "http_server_request_duration_seconds_bucket", part: :bucket},
        %{prom: "http_server_request_duration_seconds_sum", part: :sum},
        %{prom: "http_server_request_duration_seconds_count", part: :count}
      ],
      "queue.depth" => [%{prom: "queue_depth", part: :value}]
    },
    insights: %{
      @ins => %{
        "kind" => "trends",
        "series" => [%{"event" => "signup"}],
        "viz" => %{"type" => "bar"}
      }
    },
    connectors: %{"prod-prom" => "prometheus", "tempo" => "tempo"}
  }

  @kinds %{
    "metric" => [
      %{
        "signal" => "krm",
        "name" => "system.cpu.utilization",
        "aggregation" => "avg",
        "by" => ["monitor", "state"],
        "matchers" => [["monitor", "=~", "${monitor}"], ["state", "!=", "idle"]]
      },
      %{
        "signal" => "krm",
        "name" => "system.network.io",
        "aggregation" => "rate",
        "by" => ["direction"],
        "matchers" => [["monitor", "=", @krm]]
      },
      %{"signal" => "krm", "name" => "system.memory.utilization", "aggregation" => "p95"},
      %{
        "name" => "http.server.request.duration",
        "aggregation" => "avg",
        "by" => ["service.name"]
      },
      %{"name" => "queue.depth", "matchers" => [["queue", "=", "${queue}"]], "source" => "tempo"},
      %{"name" => "never.seen"},
      %{"promql" => "sum(rate(http_requests_total[5m]))", "legend" => "all"},
      %{
        "queries" => [
          %{"lang" => "promql", "query" => "up", "legend" => "{{job}}"},
          %{"lang" => "logql", "query" => ~s|sum(count_over_time({level="error"} [$__auto]))|}
        ]
      }
    ],
    "log_volume" => [
      %{},
      %{
        "service" => "${service}",
        "min_severity" => 13,
        "contains" => ~s(say "hi"),
        "breakdown" => "service"
      },
      %{"logql" => ~s|sum(rate({service_name="api"} [5m]))|}
    ],
    "log_stream" => [
      %{"service" => "api", "limit" => 100},
      %{"logql" => ~s({service_name="api"} |= "x")}
    ],
    "trace_stats" => [
      %{},
      %{"service" => "api", "breakdown" => "span_name", "min_duration_ms" => 100},
      %{"traceql" => "{ status = error } | rate()"}
    ],
    "trace_list" => [
      %{"service" => "${service}", "status" => "error", "order" => "slowest", "limit" => 10},
      %{"traceql" => "{ duration > 1s }"}
    ],
    "web_vitals" => [%{"page" => "/pricing", "device" => "mobile"}],
    "node_status" => [%{"monitor" => "${monitor}", "state" => "online"}],
    "top_processes" => [%{"monitor" => @krm, "by" => "memory", "limit" => 5}],
    "external" => [
      %{"connector" => "prod-prom", "op" => "query_range", "query" => "up"},
      %{"connector" => "tempo", "op" => "search", "query" => "{ status = error }"}
    ],
    "unsupported" => [
      %{
        "reason" => "PromQL: unsupported subqueries",
        "construct" => "subqueries",
        "language" => "promql",
        "query" => "max_over_time(up[1h:1m])",
        "tile" => "metric"
      }
    ]
  }

  defp dashboard(tiles, attrs \\ %{}) do
    tiles =
      tiles
      |> Enum.with_index(1)
      |> Enum.map(fn {t, i} ->
        Map.merge(%{"id" => "t#{i}", "title" => "Tile #{i}", "w" => 6, "h" => 3}, t)
      end)

    struct!(
      %Dashboards{
        id: "dsh_01h455vb4pex5vsknk084sn02q",
        name: "Board",
        variables: %{"range" => "24h"},
        tiles: tiles
      },
      attrs
    )
  end

  defp golden(file, json) do
    path = Path.join(@dir, file)
    text = Generate.encode(json, pretty: true) <> "\n"

    if @update,
      do: File.write!(path, text),
      else:
        assert(
          File.read!(path) == text,
          "#{file} differs from its golden (KET_GOLDEN_UPDATE=1 rewrites it)"
        )
  end

  defp fixture(name),
    do: [@dir, "import", name <> ".json"] |> Path.join() |> File.read!() |> Jason.decode!()

  defp values("prom_label", "node_uname_info", "job"), do: ["node"]

  defp values("prom_label", ~s(node_uname_info{job="node"}), "instance"),
    do: ["web-1:9100", "web-2:9100"]

  defp values("prom_label", "node_disk_io_time_seconds_total", "device"),
    do: ["sda", "sdb", "nvme0n1"]

  defp values(_, _, _), do: []

  defp plan!(json, opts \\ []) do
    {:ok, p} = Import.plan(json, Keyword.merge([values: &values/3], opts))
    p
  end

  # the dashboard an import saves
  defp imported(p, skip \\ []) do
    {:ok, attrs} = Import.attrs(p, skip, nil)
    {grafana, attrs} = Map.pop(attrs, :grafana)
    # as the JSON column gives it back
    {struct!(Dashboards, Map.put(attrs, :id, "dsh_x")),
     grafana |> Jason.encode!() |> Jason.decode!()}
  end

  defp export({d, grafana}, ctx \\ @ctx) do
    {json, _notes} = Export.build(d, grafana, ctx)
    json |> Jason.encode!() |> Jason.decode!()
  end

  describe "export" do
    for kind <- Map.keys(@kinds) do
      test "golden: #{kind}" do
        kind = unquote(kind)
        tiles = for c <- @kinds[kind], do: %{"type" => kind, "config" => c}
        {json, notes} = Export.build(dashboard(tiles), nil, @ctx)
        golden("export/#{kind}.json", %{"dashboard" => json, "notes" => notes})
      end
    end

    test "golden: insights, text, widgets, actions, params and a live board" do
      tiles = [
        %{"type" => "insight", "insight_id" => @ins},
        %{"type" => "stat", "insight_id" => @ins, "w" => 3, "h" => 1},
        %{
          "type" => "query",
          "query" => %{"kind" => "sql", "dialect" => "ketql", "query" => "SELECT 1 AS n"}
        },
        %{"type" => "text", "text" => "## Notes"},
        %{"type" => "widget", "widget" => "events.top"},
        %{"type" => "action", "action" => %{"script" => "ops", "job" => "restart"}},
        %{
          "type" => "metric",
          "config" => %{"promql" => ~s(up{job="${job}"})},
          "viz" => %{
            "mode" => "value",
            "unit" => "percent",
            "decimals" => 1,
            "max" => 100,
            "thresholds" => [%{"value" => 80, "color" => "red"}]
          }
        }
      ]

      d =
        dashboard(tiles, %{
          live: true,
          live_step: 5,
          live_window_s: 900,
          variables: %{
            "params" => %{
              "monitor" => @krm,
              "job" => "",
              "service" => "a|b",
              "size" => "s",
              "mount" => ""
            },
            "param_sources" => %{
              "monitor" => %{"kind" => "krm_monitor", "multi" => true, "title" => "Node"},
              "service" => %{"kind" => "loki_label", "label" => "service_name", "multi" => true},
              "size" => %{"kind" => "options", "options" => ["s", "m"]},
              "mount" => %{
                "kind" => "krm_label",
                "metric" => "system.filesystem.utilization",
                "label" => "system.filesystem.mountpoint"
              }
            }
          }
        })

      {json, notes} = Export.build(d, nil, @ctx)
      golden("export/board.json", %{"dashboard" => json, "notes" => notes})

      # what Infinity posts is JSON once Grafana filled its built-ins
      bodies =
        for p <- json["panels"], t <- p["targets"] || [], b = t["url_options"]["data"], do: b

      assert length(bodies) == 3

      for b <- bodies,
          do:
            assert(
              {:ok, %{"from" => 0}} = ~r/\$\{__\w+\}/ |> Regex.replace(b, "0") |> Jason.decode()
            )

      assert json["refresh"] == "5s"
      assert json["time"]["from"] == "now-15m"

      # provisioned uids, Ket's own plugin, and no public URL
      {json, _} = Export.build(d, nil, %{@ctx | datasource: :provisioned, target_plugin: :ket})
      refute json["__inputs"]

      assert hd(json["panels"])["datasource"] == %{
               "type" => "ket-ket-datasource",
               "uid" => "ket-#{@env}"
             }

      assert List.last(json["panels"])["datasource"]["uid"] == "ket-prom-#{@env}"

      {json, _} = Export.build(d, nil, %{@ctx | base_url: nil})
      assert Enum.any?(json["templating"]["list"], &(&1["name"] == "ket_url"))
    end

    test "every query it writes is inside Ket's subset" do
      vars = %{"monitor" => "", "queue" => "", "service" => ""}

      for {kind, configs} <- @kinds, kind not in ["unsupported"], c <- configs do
        {p, _} = Export.panel(%{"type" => kind, "config" => c}, @ctx)

        for t <- p["targets"] do
          lang =
            %{"prometheus" => "promql", "loki" => "logql", "tempo" => "traceql"}[
              t["datasource"]["type"]
            ]

          q = t["expr"] || t["query"]
          assert {:ok, _} = Tiles.check(lang, q, vars), "#{kind}: #{q}"
        end
      end
    end
  end

  describe "import" do
    for name <- ~w(node loki tempo mixed unsupported) do
      test "golden: #{name}" do
        name = unquote(name)
        p = name |> fixture() |> plan!()

        golden("import/#{name}.plan.json", %{
          "name" => p.name,
          "datasources" => p.datasources,
          "variables" => p.variables,
          "warnings" => p.warnings,
          "tiles" =>
            Enum.map(
              p.tiles,
              &Map.take(&1, [
                :key,
                :section,
                :panel_type,
                :title,
                :status,
                :notes,
                :construct,
                :tile
              ])
            )
        })
      end

      test "an untouched import exports to what it was: #{name}" do
        json = fixture(unquote(name))
        assert json |> plan!() |> imported() |> export() == json
      end
    end

    test "a data source mapped by hand, or left out" do
      p =
        "unsupported" |> fixture() |> plan!(datasources: %{"loki-main" => "skip", "db" => "loki"})

      by = Map.new(p.tiles, &{&1.key, &1})
      assert %{status: "text", notes: ["its data source loki-main is not" <> _]} = by["g2"]
      assert %{mapping: "skip"} = Enum.find(p.datasources, &(&1.key == "loki-main"))
      # a mapping needs a query of that language
      assert %{status: "text"} = by["g5"]
    end

    test "what people paste: API answers, resources, old rows; and what is no dashboard" do
      d = fixture("tempo")
      assert plan!(%{"dashboard" => d, "meta" => %{}}).name == "Traces"

      assert plan!(%{
               "apiVersion" => "dashboard.grafana.app/v1beta1",
               "kind" => "Dashboard",
               "spec" => d
             }).name == "Traces"

      old = %{
        "title" => "Old",
        "rows" => [
          %{
            "title" => "R",
            "showTitle" => true,
            "panels" => [
              %{
                "id" => 1,
                "type" => "graph",
                "span" => 6,
                "title" => "G",
                "datasource" => "Prom",
                "stack" => true,
                "yaxes" => [%{"format" => "bytes"}],
                "targets" => [%{"expr" => "up"}]
              },
              %{
                "id" => 2,
                "type" => "singlestat",
                "span" => 6,
                "format" => "percent",
                "valueName" => "avg",
                "targets" => [%{"expr" => "up"}]
              }
            ]
          }
        ]
      }

      assert [%{tile: %{"text" => "## R"}}, g, s] = plan!(old).tiles
      assert %{"w" => 6, "viz" => %{"mode" => "stacked", "unit" => "bytes"}} = g.tile
      assert %{"viz" => %{"mode" => "value", "unit" => "percent", "calc" => "mean"}} = s.tile

      assert {:error, %{message: "this is Grafana's new schema" <> _}} =
               Import.plan(%{"elements" => %{}, "layout" => %{}})

      assert {:error, %{message: "this is not a Grafana dashboard" <> _}} =
               Import.plan(%{"a" => 1})

      assert {:error, _} = Import.plan([1])
    end

    test "garbage in every field does not raise" do
      junk = [nil, 1, "x", [], %{}, [1], %{"a" => 1}]

      for a <- junk, b <- junk do
        p = %{
          "id" => a,
          "type" => "timeseries",
          "title" => b,
          "gridPos" => a,
          "targets" => [%{"expr" => b, "datasource" => a}, a],
          "fieldConfig" => b,
          "options" => a,
          "datasource" => b,
          "repeat" => a,
          "maxPerRow" => b,
          "transformations" => a,
          "yaxes" => b,
          "ket" => a
        }

        assert {:ok, plan} =
                 Import.plan(%{
                   "title" => a,
                   "description" => b,
                   "panels" => [p, Map.put(p, "type", a), Map.put(p, "type", "row"), a],
                   "time" => a,
                   "templating" => %{
                     "list" => [
                       a,
                       %{
                         "name" => "v",
                         "type" => "query",
                         "query" => b,
                         "current" => a,
                         "datasource" => b
                       },
                       %{"name" => "c", "type" => "custom", "query" => a, "label" => b},
                       %{"name" => "x", "type" => "constant", "query" => "a|b"}
                     ]
                   },
                   "annotations" => b,
                   "__inputs" => a,
                   "ket" => b
                 })

        assert is_binary(plan.name)

        # and what it keeps exports: a panel of its own, one that repeats, one without a chart, changed or not
        {d, g} = imported(plan)
        assert %{"panels" => [_ | _]} = export({d, g})
        tiles = Enum.map(d.tiles, &Map.merge(&1, %{"w" => 3, "viz" => %{"unit" => "s"}}))
        assert %{"panels" => [_ | _]} = export({%{d | tiles: tiles}, g})
      end

      # a repeat over a constant with a junk maxPerRow, whole dashboard fields and hashed panels of junk
      for a <- junk ++ [0, 1.5, -1] do
        p = %{"id" => 1, "type" => "stat", "repeat" => "x", "maxPerRow" => a, "gridPos" => a}

        search = %{
          "queryType" => "traceqlSearch",
          "filters" => [%{"tag" => "t", "value" => a}, %{"tag" => "u", "value" => [a]}]
        }

        json = %{
          "panels" => [
            Map.put(p, "targets", [%{"expr" => "up"}]),
            %{"type" => "traces", "targets" => [search], "datasource" => %{"type" => "tempo"}},
            %{
              "type" => "text",
              "options" => a,
              "targets" => [a, %{"url_options" => a}],
              "ket" => %{"tile" => %{"type" => "text", "text" => "x"}, "hash" => "x"}
            },
            %{"type" => "row", "collapsed" => true, "panels" => a}
          ],
          "templating" => if(a == 0, do: %{"list" => 0}, else: a),
          "__inputs" => a
        }

        repeats = %{"list" => [%{"name" => "x", "type" => "constant", "query" => "a|b"}]}

        for json <- [json, %{json | "templating" => repeats}],
            do: assert(%{"panels" => [_ | _]} = json |> plan!() |> imported() |> export())
      end
    end

    test "copies of repeats stop at the panel limit instead of being made first" do
      many = 1..50 |> Enum.map_join("|", &"v#{&1}")
      vars = for n <- ["r", "p"], do: %{"name" => n, "type" => "constant", "query" => many}

      panels =
        for i <- 1..999,
            do: %{"id" => i, "type" => "text", "repeat" => "p", "options" => %{"content" => "$p"}}

      row = %{"id" => 1000, "type" => "row", "repeat" => "r"}
      json = %{"panels" => [row | panels], "templating" => %{"list" => vars}}

      # 2.5 million copies otherwise: the work done is bounded, whatever the machine
      {:reductions, before} = Process.info(self(), :reductions)
      assert length(plan!(json).tiles) == 1000
      {:reductions, now} = Process.info(self(), :reductions)
      assert now - before < 50_000_000
    end

    test "panels that share an id get the same keys every time" do
      panels = for t <- ["a", "b", "c"], do: %{"id" => 7, "type" => "text", "title" => t}
      keys = fn -> for t <- plan!(%{"panels" => panels}).tiles, do: t.key end
      assert keys.() == ["g7", "g7-d2", "g7-d3"]
      assert keys.() == keys.()
    end

    test "an action button in a file asks first, and the preview says what it runs" do
      action = %{
        "script" => "ops",
        "job" => "wipe",
        "label" => "Refresh",
        "confirm" => false,
        "params" => [%{"name" => "all", "type" => "boolean", "default" => true}]
      }

      d = dashboard([%{"type" => "action", "action" => action}])
      assert [t] = {d, nil} |> export() |> plan!() |> Map.get(:tiles)
      assert t.tile["action"] == %{action | "confirm" => true}
      assert t.status == "approximate"
      assert [note] = t.notes

      assert note =~
               "runs the job wipe of your script ops with all = true: it asks before each run"
    end

    test "more than 50 tiles: the keys to leave out" do
      panels =
        for i <- 1..60,
            do: %{
              "id" => i,
              "type" => "timeseries",
              "title" => "P#{i}",
              "gridPos" => %{"x" => 0, "y" => i, "w" => 24, "h" => 8},
              "targets" => [%{"expr" => "up"}]
            }

      p = plan!(%{"title" => "Big", "panels" => panels})
      assert length(p.tiles) == 60
      assert {:error, %{message: m}} = Import.attrs(p, [], nil)
      assert m =~ "leave out at least 10"
      assert {:ok, %{tiles: tiles}} = Import.attrs(p, for(i <- 1..10, do: "g#{i}"), "Mine")
      assert length(tiles) == 50
      assert {:error, _} = Import.attrs(p, Enum.map(p.tiles, & &1.key), nil)
    end

    test "grafana.com pages are read as their download" do
      want = "https://grafana.com/api/dashboards/1860/revisions/latest/download"

      assert Import.download("https://grafana.com/grafana/dashboards/1860-node-exporter-full/") ==
               want

      assert Import.download(" https://grafana.com/grafana/dashboards/1860 ") == want

      assert Import.download("https://grafana.com/api/dashboards/1860/revisions/latest/download") ==
               want

      assert Import.download("https://grafana.example.com/d/abc/x") ==
               "https://grafana.example.com/d/abc/x"
    end
  end

  describe "round trips with changes" do
    test "a changed title, size, unit and query overlay the original panel; a new tile joins" do
      {d, g} = "node" |> fixture() |> plan!() |> imported()

      tiles =
        d.tiles
        |> Enum.map(fn
          %{"id" => "g4"} = t ->
            %{t | "title" => "CPU", "viz" => Map.put(t["viz"], "unit", "percent")}

          %{"id" => "g2"} = t ->
            put_in(t, ["config", "promql"], "up")

          %{"id" => "g3"} = t ->
            %{t | "w" => 6}

          t ->
            t
        end)
        |> Kernel.++([%{"id" => "new", "type" => "text", "text" => "hi", "w" => 12, "h" => 2}])

      json = export({%{d | tiles: tiles}, g})
      by = Map.new(json["panels"], &{&1["id"], &1})
      original = Map.new(fixture("node")["panels"], &{&1["id"], &1})

      assert by[4]["title"] == "CPU"
      assert by[4]["description"] == "Per mode"
      assert by[4]["targets"] == original[4]["targets"]
      assert by[4]["fieldConfig"]["defaults"]["unit"] == "percent"
      assert [%{"expr" => "up"}] = by[2]["targets"]
      assert by[3]["gridPos"]["w"] == 12
      # the repeated panel is still one panel that repeats
      assert Enum.count(json["panels"], &(&1["repeat"] == "disk")) == 1
      # the collapsed row still holds its panels, and what was added below it in Ket
      assert [_, _, %{"type" => "text", "ket" => _}] =
               Enum.find(json["panels"], &(&1["title"] == "Details"))["panels"]

      # places never overlap
      boxes =
        for p <- json["panels"],
            g = p["gridPos"],
            x <- g["x"]..(g["x"] + g["w"] - 1),
            y <- g["y"]..(g["y"] + g["h"] - 1),
            do: {x, y}

      assert boxes == Enum.uniq(boxes)
    end

    test "a picked value and a new range follow" do
      {d, g} = "node" |> fixture() |> plan!() |> imported()
      vars = d.variables |> put_in(["params", "disk"], "sda|sdb") |> Map.put("range", "7d")
      json = export({%{d | variables: vars}, g})

      assert Enum.find(json["templating"]["list"], &(&1["name"] == "disk"))["current"]["value"] ==
               ["sda", "sdb"]

      assert json["time"]["from"] == "now-7d"
    end

    test "a skipped original leaves its copies standing" do
      p = "node" |> fixture() |> plan!()
      json = p |> imported(["g6"]) |> export()

      assert ["Disk sdb", "Disk nvme0n1"] ==
               for(%{"title" => "Disk " <> _ = t} <- json["panels"], do: t)

      refute Enum.any?(json["panels"], & &1["repeat"])
    end

    test "a Ket export imports to the same dashboard, and exports the same again" do
      tiles =
        for({kind, cs} <- Enum.sort(@kinds), c <- cs, do: %{"type" => kind, "config" => c}) ++
          [
            %{"type" => "insight", "insight_id" => @ins},
            %{"type" => "text", "text" => "## Notes"}
          ]

      d =
        dashboard(tiles, %{
          live: true,
          live_step: 5,
          live_window_s: 900,
          variables: %{
            "range" => "7d",
            "params" => %{"monitor" => @krm, "queue" => "", "service" => ""},
            "param_sources" => %{"monitor" => %{"kind" => "krm_monitor", "multi" => true}}
          }
        })

      json = export({d, nil})
      {d2, g2} = json |> plan!() |> imported()
      assert d2.tiles == d.tiles
      assert d2.variables == d.variables
      assert {d2.live, d2.live_step, d2.live_window_s} == {true, 5, 900}
      assert export({d2, g2}) == json

      # edited in Grafana: that panel is read as Grafana has it, a moved title follows
      edited =
        update_in(json, ["panels"], fn ps ->
          Enum.map(ps, fn
            %{"ket" => %{"tile" => %{"config" => %{"promql" => _}}}} = p ->
              put_in(p, ["targets"], [Map.put(hd(p["targets"]), "expr", "up")])

            %{"type" => "logs"} = p ->
              Map.put(p, "title", "Renamed")

            p ->
              p
          end)
        end)

      tiles = plan!(edited).tiles
      assert Enum.any?(tiles, &(&1.tile["config"]["promql"] == "up"))

      assert Enum.any?(
               tiles,
               &match?(
                 %{
                   "type" => "log_stream",
                   "title" => "Renamed",
                   "config" => %{"service" => "api"}
                 },
                 &1.tile
               )
             )
    end
  end
end
