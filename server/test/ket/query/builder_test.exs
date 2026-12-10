defmodule Ket.Query.BuilderTest do
  # The visual query builder's model (15 §7.2–§7.4, #292): canonical KetQL, reading it back, the round trip on
  # generated states, positioned reasons for what does not fit, and the golden SQL of every operator, measure,
  # relation and formula per analytics dialect (Doris included). Pure: test/ket/insights/sql_builder_test.exs runs
  # the same states on ClickHouse and DuckDB.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Krm.Metrics
  alias Ket.Query.{Builder, KetQL}
  alias Ket.Test.{BuilderCases, Golden}

  @coh Ket.ID.encode("coh", <<1::128>>)
  @usr Ket.ID.encode("usr", <<2::128>>)

  defp topts,
    do: [
      database: "db",
      group_types: %{"company" => 0},
      cohorts: [],
      variables: BuilderCases.variables()
    ]

  defp build!(state) do
    {:ok, q} = Builder.build(state)
    q
  end

  defp translate!(q) do
    {:ok, t} = KetQL.translate(q, topts())
    %{sql: t.sql, params: t.params, settings: []}
  end

  describe "build" do
    test "a summary prints one clause per line, columns qualified, names defaulted" do
      state = %{
        "source" => "events",
        "filters" => %{"all" => [%{"ref" => "events.event", "op" => "eq", "value" => "purchase"}]},
        "summarize" => %{
          "measures" => [%{"fn" => "count"}],
          "bucket" => %{"ref" => "events.timestamp", "unit" => "day"}
        },
        "limit" => 100
      }

      assert build!(state) ==
               "SELECT toStartOfDay(events.timestamp) AS day, count() AS count\nFROM events\n" <>
                 "WHERE events.event = 'purchase'\nGROUP BY toStartOfDay(events.timestamp)\nLIMIT 100"
    end

    test "the plan's example state" do
      state = %{
        "source" => "events",
        "joins" => [%{"relation" => "events.user"}],
        "columns" => [
          %{"ref" => "events.timestamp"},
          %{
            "formula" => "round(properties.amount / 100, 2)",
            "as" => "Amount",
            "type" => "Float64"
          }
        ],
        "filters" => %{
          "all" => [
            %{"ref" => "events.event", "op" => "eq", "value" => "purchase"},
            %{
              "ref" => "events.timestamp",
              "op" => "in_last",
              "value" => %{"n" => 30, "unit" => "day"}
            },
            %{
              "any" => [
                %{"ref" => "user", "op" => "in_cohort", "value" => @coh},
                %{"ref" => "user.properties.plan", "op" => "in", "value" => ["pro", "team"]}
              ]
            }
          ]
        },
        "summarize" => %{
          "measures" => [
            %{"fn" => "count"},
            %{"fn" => "uniq", "ref" => "events.user_id", "as" => "Buyers"},
            %{"fn" => "p95", "ref" => "events.properties.amount"}
          ],
          "group_by" => [%{"ref" => "user.properties.country"}],
          "bucket" => %{"ref" => "events.timestamp", "unit" => "day", "tz" => "Europe/Rome"},
          "having" => [%{"ref" => "Buyers", "op" => "gt", "value" => 10}]
        },
        "sort" => [%{"ref" => "Buyers", "dir" => "desc"}],
        "limit" => 100,
        "viz" => %{"type" => "bar", "x" => "country", "y" => ["Buyers"]}
      }

      assert build!(state) ==
               """
               SELECT toStartOfDay(events.timestamp, 'Europe/Rome') AS day, toString(user.properties.country) AS country, \
               count() AS count, uniqExact(events.user_id) AS Buyers, \
               quantile(0.95)(toFloat64OrNull(toString(properties.amount))) AS p95_amount
               FROM events
               WHERE events.event = 'purchase' AND events.timestamp >= (now64() - INTERVAL 30 DAY) AND \
               (inCohort('#{@coh}') OR toString(user.properties.plan) IN ('pro', 'team'))
               GROUP BY toStartOfDay(events.timestamp, 'Europe/Rome'), toString(user.properties.country)
               HAVING uniqExact(events.user_id) > 10
               ORDER BY Buyers DESC
               LIMIT 100\
               """

      # the formula column is kept (raw mode shows it), the viz is stored, neither prints in a summary
      assert {:ok, %{"columns" => [%{"formula" => _}], "viz" => %{"type" => "bar"}}} =
               Builder.cast(state)
    end

    test "raw columns, formulas with KetQL names and typed reads, backticked names" do
      state = %{
        "source" => "events",
        "columns" => [
          %{"ref" => "events.properties.$os"},
          %{"ref" => "events.properties.my key", "as" => "My key"},
          %{"formula" => "extract(properties.url, 'id=(\\\\d+)')", "as" => "id"},
          %{"formula" => "weekday(timestamp) + 1", "as" => "wd"}
        ],
        "sort" => [%{"ref" => "events.properties.plan", "dir" => "asc"}]
      }

      assert build!(state) ==
               "SELECT properties.$os, properties.`my key` AS `My key`, " <>
                 "regexpExtract(toString(properties.url), 'id=(\\\\d+)', 1) AS id, toDayOfWeek(timestamp) + 1 AS wd\n" <>
                 "FROM events\nORDER BY toString(properties.plan) ASC"
    end

    test "an aggregated relation prints its subquery join" do
      state = %{
        "source" => "users",
        "joins" => [
          %{
            "relation" => "users.events",
            "measures" => [%{"fn" => "count"}],
            "within" => %{"n" => 30, "unit" => "day"}
          }
        ],
        "columns" => [%{"ref" => "users.user_id"}, %{"ref" => "their_events.count"}]
      }

      assert build!(state) ==
               "SELECT users.user_id, their_events.count\nFROM users\n" <>
                 "LEFT JOIN (SELECT user_id, toNullable(count()) AS count FROM events WHERE timestamp >= (now64() - INTERVAL 30 DAY) " <>
                 "GROUP BY user_id) AS their_events USING (user_id)"
    end

    test "groups are canonical: one kind flattened, one-item groups unwrapped" do
      a = %{"ref" => "events.event", "op" => "eq", "value" => "a"}
      b = %{"ref" => "events.event", "op" => "eq", "value" => "b"}
      nested = %{"all" => [%{"all" => [a, %{"any" => [b]}]}]}

      assert {:ok, %{"filters" => %{"all" => [^a, ^b]}}} =
               Builder.cast(%{"source" => "events", "filters" => nested})

      assert {:ok, %{"filters" => %{"any" => [^a, ^b]}}} =
               Builder.cast(%{
                 "source" => "events",
                 "filters" => %{"all" => [%{"any" => [a, b]}]}
               })
    end

    test "every relation of a view is listed" do
      assert ["events.user", "events.session", "events.group"] =
               Enum.map(Builder.relations("events"), & &1.id)

      assert [
               "users.user",
               "users.events",
               "users.crashes",
               "users.feedback",
               "users.ai_requests"
             ] =
               Enum.map(Builder.relations("users"), & &1.id)

      assert ["krm_series.samples", "krm_series.rollups"] =
               Enum.map(Builder.relations("krm_series"), & &1.id)
    end
  end

  describe "cast errors name the failing path" do
    for {name, state, path} <- [
          {"unknown source", %{"source" => "nope"}, "source"},
          {"unknown operator",
           %{
             "source" => "events",
             "filters" => %{"all" => [%{"ref" => "events.event", "op" => "like"}]}
           }, "filters.all.0.op"},
          {"operator of another type",
           %{
             "source" => "events",
             "filters" => %{
               "all" => [%{"ref" => "events.event", "op" => "gt", "value" => 1, "type" => "text"}]
             }
           }, "filters.all.0.op"},
          {"number op with text",
           %{
             "source" => "events",
             "filters" => %{"all" => [%{"ref" => "events.x", "op" => "gt", "value" => "a"}]}
           }, "filters.all.0.value"},
          {"too deep",
           %{
             "source" => "events",
             "filters" => %{
               "all" => [
                 %{
                   "any" => [
                     %{
                       "all" => [
                         %{
                           "any" => [
                             %{"ref" => "events.a", "op" => "is_set"},
                             %{"ref" => "events.b", "op" => "is_set"}
                           ]
                         },
                         %{"ref" => "events.c", "op" => "is_set"}
                       ]
                     },
                     %{"ref" => "events.d", "op" => "is_set"}
                   ]
                 }
               ]
             }
           }, "filters.all.0.any.0.all.0"},
          {"user sugar without a user",
           %{"source" => "groups", "columns" => [%{"ref" => "user.properties.x"}]},
           "columns.0.ref"},
          {"formula outside the whitelist",
           %{"source" => "events", "columns" => [%{"formula" => "sleep(1)", "as" => "x"}]},
           "columns.0.formula"},
          {"formula without a name",
           %{"source" => "events", "columns" => [%{"formula" => "1 + 1"}]}, "columns.0.as"},
          {"having on a non-measure",
           %{
             "source" => "events",
             "summarize" => %{
               "measures" => [%{"fn" => "count"}],
               "having" => [%{"ref" => "x", "op" => "gt", "value" => 1}]
             }
           }, "summarize.having.0.ref"},
          {"sort by a non-output in a summary",
           %{
             "source" => "events",
             "summarize" => %{"measures" => [%{"fn" => "count"}]},
             "sort" => [%{"ref" => "events.event"}]
           }, "sort.0.ref"},
          {"unknown relation",
           %{"source" => "events", "joins" => [%{"relation" => "events.events"}]},
           "joins.0.relation"},
          {"has on a property",
           %{
             "source" => "events",
             "filters" => %{
               "all" => [%{"ref" => "events.properties.t", "op" => "has", "value" => "a"}]
             }
           }, "filters.all.0.op"},
          {"limit", %{"source" => "events", "limit" => 10_001}, "limit"}
        ] do
      test name do
        assert {:error, %Ket.Error{code: :invalid_input, details: %{path: unquote(path)}}} =
                 Builder.cast(unquote(Macro.escape(state)))
      end
    end
  end

  describe "unbuild" do
    test "hand-written neighbours map onto the state" do
      q =
        "SELECT properties.$os AS os, COUNT(*) AS n, count(DISTINCT user_id) AS users FROM events " <>
          "WHERE timestamp >= now() - INTERVAL 7 DAY AND event <> 'x' GROUP BY os HAVING n > 1 ORDER BY n DESC LIMIT 5;"

      assert {:ok, s} = Builder.unbuild(q)

      assert s == %{
               "source" => "events",
               "filters" => %{
                 "all" => [
                   %{
                     "ref" => "events.timestamp",
                     "op" => "in_last",
                     "value" => %{"n" => 7, "unit" => "day"}
                   },
                   %{"ref" => "events.event", "op" => "neq", "value" => "x"}
                 ]
               },
               "summarize" => %{
                 "group_by" => [%{"ref" => "events.properties.$os"}],
                 "measures" => [
                   %{"fn" => "count", "as" => "n"},
                   %{"fn" => "uniq", "ref" => "events.user_id", "as" => "users"}
                 ],
                 "having" => [%{"ref" => "n", "op" => "gt", "value" => 1}]
               },
               "sort" => [%{"ref" => "n", "dir" => "desc"}],
               "limit" => 5
             }
    end

    test "GROUP BY position and the sugar relations it reads" do
      assert {:ok,
              %{
                "joins" => [
                  %{"relation" => "events.user"},
                  %{"relation" => "events.group", "type" => "company"}
                ]
              } = s} =
               Builder.unbuild(
                 "SELECT user.properties.plan AS plan, groups.company.properties.name AS co, count() AS c FROM events GROUP BY 1, 2"
               )

      assert %{
               "summarize" => %{
                 "group_by" => [
                   %{"ref" => "user.properties.plan"},
                   %{"ref" => "groups.company.properties.name", "as" => "co"}
                 ]
               }
             } = s
    end

    for {q, msg, line, col} <- [
          {"SELECT event, row_number() OVER () FROM events", "Uses a window function", 1, 28},
          {"WITH x AS (SELECT 1) SELECT * FROM x", "Uses a WITH clause", 1, 1},
          {"SELECT * FROM events UNION ALL SELECT * FROM events", "Uses UNION", 1, 22},
          {"SELECT * FROM (SELECT 1)", "Reads from a subquery or a table function", 1, 15},
          {"SELECT * FROM events WHERE event LIKE 'a%'", "Uses LIKE", 1, 34},
          {"SELECT CASE WHEN 1 THEN 2 END AS x FROM events", "Uses CASE", 1, 8},
          {"SELECT DISTINCT event FROM events", "Uses SELECT DISTINCT", 1, 8},
          {"SELECT e.event FROM events AS e", "Uses a table alias", 1, 28},
          {"SELECT * FROM events LEFT JOIN sessions ON 1",
           "Uses a join the builder has no relation for", 1, 22},
          {"SELECT sleep(1) AS x FROM events", "sleep has no formula function", 1, 8},
          {"SELECT * FROM my_saved_view",
           "Reads my_saved_view, which is not a view the builder offers", 1, 15},
          {"SELECT * FROM events LIMIT 5 OFFSET 2", "Uses OFFSET", 1, 30},
          {"SELECT * FROM events HAVING count() > 1", "Uses HAVING without a summary", 1, 29},
          {"SELECT * FROM events WHERE event = {e:String}", "Uses a query parameter", 1, 36},
          {"SELECT event, count() FROM events", "event is neither grouped nor summarized", 1, 8},
          {"SELECT x::Int32 AS y FROM events", "Uses ::", 1, 9},
          {"SELECT *\nFROM events\nWHERE quantile(0.3)(x) > 1",
           "quantile(0.3)(x) is not a column", 3, 7}
        ] do
      test "does not fit: #{msg}" do
        assert {:error, [%{message: unquote(msg), line: unquote(line), column: unquote(col)}]} =
                 Builder.unbuild(unquote(q))
      end
    end
  end

  describe "round trip" do
    test "every shared case builds, reads back and builds the same text" do
      states =
        Enum.map(BuilderCases.conditions(), &BuilderCases.count_state(elem(&1, 1))) ++
          Enum.map(BuilderCases.states(), &elem(&1, 1)) ++
          Enum.map(BuilderCases.formulas(), &BuilderCases.formula_state(elem(&1, 0)))

      for s <- states do
        q = build!(s)
        assert {:ok, s2} = Builder.unbuild(q), q
        assert build!(s2) == q
      end
    end

    property "build → unbuild → build is byte-identical on generated states, and the KetQL translates" do
      check all(s <- state_gen(), max_runs: 300) do
        q = build!(s)
        assert {:ok, s2} = Builder.unbuild(q), q
        assert build!(s2) == q
        assert {:ok, _} = KetQL.translate(q, topts())
      end
    end
  end

  describe "goldens per dialect" do
    @describetag :golden

    test "every operator × type" do
      check_group(
        "builder",
        :operators,
        Enum.map(BuilderCases.conditions(), fn {n, c, _} -> {n, BuilderCases.count_state(c)} end)
      )
    end

    test "summaries, buckets, relations and arrays" do
      check_group("builder", :states, BuilderCases.states())
    end

    test "formula functions" do
      check_group(
        "builder",
        :formulas,
        Enum.map(BuilderCases.formulas(), fn {f, _} -> {f, BuilderCases.formula_state(f)} end)
      )
    end

    # #554 (26 §15.1): the "Node metrics" preset over raw samples and rollups, and a series with its samples
    test "KRM sources" do
      mon = Ket.ID.encode("krm", <<2::128>>)

      preset = fn res, extra ->
        {:ok, s} =
          Metrics.preset(Map.merge(%{metric: "system.cpu.utilization", resolution: res}, extra))

        s
      end

      series = %{
        "source" => "krm_series",
        "joins" => [
          %{
            "relation" => "krm_series.samples",
            "measures" => [
              %{"fn" => "count"},
              %{"fn" => "max", "ref" => "krm_samples.value", "as" => "peak"}
            ],
            "within" => %{"n" => 1, "unit" => "day"}
          }
        ],
        "columns" => [
          %{"ref" => "krm_series.metric"},
          %{"ref" => "krm_series.monitor_id"},
          %{"ref" => "their_samples.count"},
          %{"ref" => "their_samples.peak"}
        ],
        "filters" => %{
          "all" => [
            %{"ref" => "krm_series.metric", "op" => "eq", "value" => "system.cpu.utilization"}
          ]
        }
      }

      check_group("builder", :krm, [
        {"node metrics raw", preset.("raw", %{})},
        {"node metrics 1h of a monitor", preset.("1h", %{monitor_ids: [mon], hours: 168})},
        {"a series with its samples", series}
      ])
    end
  end

  defp check_group(group, key, named) do
    statements =
      for {name, state} <- named do
        t = state |> build!() |> translate!()
        %{t | sql: "-- #{name}\n" <> t.sql}
      end

    Golden.check!(group, key, fn -> statements end)
  end

  # ---- generators ----

  @text_refs [
    "events.event",
    "events.properties.plan",
    "user.properties.country",
    "events.properties.$os",
    "session.os"
  ]
  @num_refs ["events.properties.amount", "session.duration"]
  @strings ["pro", "it's", "a b", "ü", "x%y", "back\\slash", "1", "--", "/*"]
  @tzs ["Europe/Rome", "America/New_York", "Asia/Kolkata"]
  @formulas [
    "round(properties.amount / 100, 2)",
    "lower(event)",
    "if(properties.amount > 500, 'big', concat(event, '!'))",
    "dateDiff('day', timestamp, toDate('2026-03-10'))",
    "(properties.amount + 1) * 2",
    "-properties.amount",
    "extract(event, 'p(u)')",
    "year(timestamp, 'Europe/Rome')",
    "coalesce(properties.plan, user.properties.country, 'none')",
    "length(trim(event)) % 3"
  ]

  defp text_value,
    do: one_of([member_of(@strings), string(:alphanumeric, min_length: 1, max_length: 6)])

  defp num_value, do: one_of([integer(-1000..1000), member_of([1.5, -2.25, 0.1, 1.0e6])])
  defp cond(ref, op, v), do: %{"ref" => ref, "op" => op, "value" => v}

  defp cond_gen do
    one_of([
      map(
        {member_of(@text_refs),
         member_of(~w(eq neq contains not_contains starts_with ends_with regex)), text_value()},
        fn {r, op, v} -> cond(r, op, v) end
      ),
      map(
        {member_of(@text_refs), member_of(~w(in nin)),
         list_of(text_value(), min_length: 1, max_length: 3)},
        fn {r, op, v} -> cond(r, op, v) end
      ),
      map({member_of(@text_refs ++ @num_refs), member_of(~w(is_set is_not_set))}, fn {r, op} ->
        %{"ref" => r, "op" => op}
      end),
      map({member_of(@num_refs), member_of(~w(eq neq gt gte lt lte)), num_value()}, fn {r, op, v} ->
        cond(r, op, v)
      end),
      map({member_of(@num_refs), num_value(), num_value()}, fn {r, a, b} ->
        cond(r, "between", [a, b])
      end),
      map({member_of(@num_refs), list_of(num_value(), min_length: 1, max_length: 3)}, fn {r, v} ->
        cond(r, "in", v)
      end),
      map({integer(1..1000), member_of(~w(minute hour day week month year))}, fn {n, u} ->
        cond("events.timestamp", "in_last", %{"n" => n, "unit" => u})
      end),
      map(
        {member_of(~w(before after)),
         member_of(["2026-03-01", "2026-03-01 10:00:00", "2026-03-01T10:00:00.5"])},
        fn {op, v} -> cond("events.timestamp", op, v) end
      ),
      constant(cond("events.timestamp", "between", ["2026-03-01", "2026-03-02 00:00:00"])),
      map({member_of(~w(day week month year)), member_of([nil | @tzs])}, fn {u, tz} ->
        Map.reject(Map.put(cond("events.timestamp", "this", u), "tz", tz), fn {_, v} ->
          v == nil
        end)
      end),
      map(member_of([nil | @tzs]), fn tz ->
        Map.reject(Map.put(cond("events.timestamp", "on", "2026-03-02"), "tz", tz), fn {_, v} ->
          v == nil
        end)
      end),
      constant(%{"ref" => "events.timestamp", "op" => "in_range"}),
      map(
        {member_of(["events.is_bot", "events.properties.vip"]), member_of(~w(is_true is_false))},
        fn {r, op} ->
          %{"ref" => r, "op" => op}
        end
      ),
      map(member_of(~w(in_cohort not_in_cohort)), &cond("user", &1, @coh)),
      constant(cond("events.user_id", "eq", @usr)),
      constant(cond("events.user_id", "in", [@usr])),
      constant(%{"op" => "dashboard_filters"})
    ])
  end

  defp group_gen(depth) do
    item =
      if depth < 3, do: one_of([cond_gen(), cond_gen(), group_gen(depth + 1)]), else: cond_gen()

    map({member_of(["all", "any"]), list_of(item, min_length: 1, max_length: 3)}, fn {k, xs} ->
      %{k => xs}
    end)
  end

  defp measure_gen do
    one_of([
      constant(%{"fn" => "count"}),
      map({member_of(@num_refs), member_of(~w(sum avg min max median p75 p90 p95 p99))}, fn {r, f} ->
        %{"fn" => f, "ref" => r}
      end),
      map(member_of(@text_refs), &%{"fn" => "uniq", "ref" => &1}),
      map(group_gen(2), &%{"fn" => "count_if", "where" => &1})
    ])
  end

  defp named_measures do
    map(list_of(measure_gen(), min_length: 1, max_length: 3), fn ms ->
      ms |> Enum.with_index() |> Enum.map(&name_even/1)
    end)
  end

  defp name_even({m, i}) when rem(i, 2) == 0, do: Map.put(m, "as", "m#{i}")
  defp name_even({m, _}), do: m

  defp summary_gen do
    gen all(
          measures <- named_measures(),
          group_by <- uniq_list_of(member_of(["events.event" | @text_refs]), max_length: 2),
          formula? <- boolean(),
          bucket <-
            one_of([
              constant(nil),
              tuple({member_of(~w(minute hour day week month year)), member_of([nil | @tzs])})
            ]),
          filters <- one_of([constant(nil), group_gen(1)]),
          having? <- boolean(),
          sort? <- boolean(),
          limit <- one_of([constant(nil), integer(1..10_000)])
        ) do
      group_by =
        Enum.map(group_by, &%{"ref" => &1}) ++ if(formula?, do: [%{"ref" => "f0"}], else: [])

      bucket =
        with {u, tz} <- bucket,
             do:
               Map.reject(%{"ref" => "events.timestamp", "unit" => u, "tz" => tz}, fn {_, v} ->
                 v == nil
               end)

      %{
        "source" => "events",
        "columns" => if(formula?, do: [%{"formula" => "lower(event)", "as" => "f0"}], else: []),
        "filters" => filters,
        "summarize" => %{
          "measures" => measures,
          "group_by" => group_by,
          "bucket" => bucket,
          "having" => if(having?, do: [%{"ref" => "m0", "op" => "gt", "value" => 1}], else: [])
        },
        "sort" => if(sort?, do: [%{"ref" => "m0", "dir" => "desc"}], else: []),
        "limit" => limit
      }
    end
  end

  defp raw_gen do
    column =
      one_of([
        map(
          member_of(@text_refs ++ @num_refs ++ ["events.timestamp", "events.user_id"]),
          &%{"ref" => &1}
        ),
        map(member_of(@formulas), &%{"formula" => &1})
      ])

    gen all(
          cols <- list_of(column, max_length: 3),
          filters <- one_of([constant(nil), group_gen(1)]),
          sort <-
            list_of(
              tuple(
                {member_of(["events.event", "events.properties.plan"]), member_of(~w(asc desc))}
              ),
              max_length: 2
            )
        ) do
      cols =
        cols
        |> Enum.with_index()
        |> Enum.map(fn {c, i} ->
          if c["formula"] || rem(i, 2) == 1, do: Map.put(c, "as", "c#{i}"), else: c
        end)

      %{
        "source" => "events",
        "columns" => cols,
        "filters" => filters,
        "sort" => Enum.map(sort, fn {r, d} -> %{"ref" => r, "dir" => d} end)
      }
    end
  end

  defp users_gen do
    gen all(
          within <- one_of([constant(nil), map(integer(1..90), &%{"n" => &1, "unit" => "day"})]),
          alias_name <- member_of([nil, "evs"]),
          country <- one_of([constant(nil), text_value()])
        ) do
      a = alias_name || "their_events"

      %{
        "source" => "users",
        "joins" => [
          %{
            "relation" => "users.events",
            "as" => alias_name,
            "within" => within,
            "measures" => [
              %{"fn" => "count"},
              %{"fn" => "sum", "ref" => "events.properties.amount", "as" => "total"}
            ]
          }
        ],
        "columns" => [
          %{"ref" => "users.user_id"},
          %{"ref" => a <> ".count"},
          %{"ref" => a <> ".total"}
        ],
        "filters" => country && %{"all" => [cond("users.last_country", "eq", country)]}
      }
    end
  end

  defp state_gen, do: one_of([summary_gen(), raw_gen(), users_gen()])
end
