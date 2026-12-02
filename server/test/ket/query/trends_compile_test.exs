defmodule Ket.Query.TrendsCompileTest do
  # Structural asserts on the compiled statement: tenant scoping, bound params, injection safety, planner
  # choice, limits. No ClickHouse needed.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]

  defp ast(over \\ %{}) do
    Map.merge(
      %{
        "kind" => "trends",
        "date_range" => %{"from" => "-30d", "to" => nil, "timezone" => "Europe/Rome"},
        "interval" => "day",
        "series" => [%{"event" => "signup", "math" => "total"}]
      },
      over
    )
  end

  defp compile!(over, opts \\ []) do
    {:ok, [c | _]} =
      Golden.check!("trends", {ast(over), @opts ++ opts}, fn ->
        Query.compile(ast(over), @opts ++ opts)
      end)

    c
  end

  defp error(over, opts \\ []) do
    {:error, %Ket.Error{} = e} = Query.compile(ast(over), @opts ++ opts)
    e
  end

  test "every branch is scoped by env_id and the env is a bound param" do
    c =
      compile!(%{"series" => [%{"event" => "a"}, %{"event" => "b", "math" => "unique_users"}]},
        prefer: :raw
      )

    assert c.params["env"] == @env
    assert length(Regex.scan(~r/env_id = \{env:UUID\}/, c.sql)) == 2
    refute c.sql =~ @env
  end

  test "event names and values are bound params, never SQL text" do
    evil = "x'); DROP TABLE events; --"

    c =
      compile!(
        %{
          "series" => [
            %{
              "event" => evil,
              "filters" => [
                %{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil},
                %{"scope" => "event", "prop" => "plan", "op" => "in", "value" => [evil, "b"]},
                %{"scope" => "event", "prop" => "plan", "op" => "contains", "value" => evil},
                %{"scope" => "event", "prop" => "plan", "op" => "regex", "value" => evil},
                %{"scope" => "user", "prop" => evil, "op" => "eq", "value" => evil}
              ]
            }
          ]
        },
        prefer: :raw
      )

    refute c.sql =~ "DROP"
    refute c.sql =~ "x'"
    assert evil in Map.values(c.params)
    assert [evil, "b"] in Map.values(c.params)
  end

  test "JSON property names are whitelisted and written as escaped identifiers" do
    c =
      compile!(%{
        "series" => [
          %{
            "event" => "a",
            "filters" => [%{"scope" => "event", "prop" => "a.b", "op" => "eq", "value" => "1"}]
          }
        ]
      })

    assert c.sql =~ "properties.`a%2Eb`"

    for bad <- [
          "x`; DROP",
          "a'b",
          "a\\b",
          "a%2Eb",
          "",
          String.duplicate("a", 129),
          "a\nb",
          "a\"b"
        ] do
      e =
        error(%{
          "series" => [
            %{
              "event" => "a",
              "filters" => [%{"scope" => "event", "prop" => bad, "op" => "is_set"}]
            }
          ]
        })

      assert e.code == :invalid_input
    end

    e = error(%{"breakdown" => %{"scope" => "event", "prop" => "x`y"}})
    assert e.code == :invalid_input
  end

  test "promoted columns win over JSON keys and $ prefixes are accepted" do
    c = compile!(%{"breakdown" => %{"scope" => "event", "prop" => "$os"}}, prefer: :raw)
    assert c.sql =~ "if(os = ''"
    refute c.sql =~ "properties."
  end

  test "settings carry the execution limits of 02 §10.5" do
    c = compile!(%{}, request_id: "req_1")
    s = c.settings
    assert s[:readonly] == 2
    assert s[:max_execution_time] == 30
    assert s[:max_memory_usage] == 2_000_000_000
    assert s[:max_bytes_before_external_group_by] == 1_000_000_000
    assert s[:max_bytes_before_external_sort] == 1_000_000_000
    assert s[:max_rows_to_read] == 5_000_000_000
    assert s[:use_query_cache] == 0
    assert s[:result_overflow_mode] == "throw"
    assert %{"env_id" => @env, "request_id" => "req_1"} = Jason.decode!(s[:log_comment])
  end

  test "planner: rollup for unfiltered total/dau on hour-aligned UTC ranges, raw otherwise" do
    utc = %{"date_range" => %{"from" => "-30d", "timezone" => "UTC"}}
    assert compile!(utc).plans == [:rollup]
    assert compile!(utc).sql =~ "event_hourly"

    assert compile!(Map.put(utc, "series", [%{"event" => "a", "math" => "dau"}])).plans == [
             :rollup
           ]

    assert compile!(Map.put(utc, "series", [%{"event" => "a", "math" => "unique_users"}])).plans ==
             [:raw]

    filtered = [
      %{"event" => "a", "filters" => [%{"scope" => "event", "prop" => "p", "op" => "is_set"}]}
    ]

    assert compile!(Map.put(utc, "series", filtered)).plans == [:raw]

    assert compile!(Map.put(utc, "breakdown", %{"scope" => "event", "prop" => "$os"})).plans == [
             :raw
           ]

    assert compile!(Map.put(utc, "exclude_bots", false)).plans == [:raw]
    assert compile!(utc, prefer: :raw).plans == [:raw]

    assert compile!(Map.put(utc, "interval", "minute") |> put_in(["date_range", "from"], "-2h")).plans ==
             [:raw]

    # an instant that is not on an hour boundary cannot come from hourly rollups
    instant = %{"date_range" => %{"from" => "2026-03-01T10:20:00Z", "timezone" => "UTC"}}
    assert compile!(instant).plans == [:raw]

    # non-UTC timezones need the whole-hour check (done against ClickHouse by Ket.Insights)
    rome = %{"date_range" => %{"from" => "-30d", "timezone" => "Europe/Rome"}}
    assert compile!(rome).plans == [:raw]
    assert compile!(rome, rollup_tz_ok: true).plans == [:rollup]
  end

  test "sql is deterministic and the second period shifts only the range" do
    {:ok, [cur, prev]} = Query.compile(ast(%{"compare" => "previous_period"}), @opts)
    assert cur.period == :current and prev.period == :previous
    assert cur.sql != prev.sql
    assert Map.keys(cur.params) -- Map.keys(prev.params) == []
    assert {:ok, [^cur, ^prev]} = Query.compile(ast(%{"compare" => "previous_period"}), @opts)
  end

  describe "limits" do
    test "date range" do
      e = error(%{"date_range" => %{"from" => "-2000d"}})
      assert e.details.max_range_days == 1100

      assert error(%{"date_range" => %{"from" => "2026-03-02", "to" => "2026-03-01"}}).code ==
               :invalid_input

      assert error(%{"date_range" => %{"from" => "yesterday"}}).code == :invalid_input

      # untrusted bounds: negative or huge relative amounts, absolute years far out
      for from <- ["--5d", "-99999999999999999999999999999999d", "-51y", "1900-01-01"],
          do: assert(error(%{"date_range" => %{"from" => from}}).code == :invalid_input)

      assert error(%{"date_range" => %{"from" => "2026-03-01", "to" => "9999-12-31"}}).code ==
               :invalid_input
    end

    test "numbers past the Float64 range are rejected, not raised on" do
      big = Integer.pow(10, 400)

      for op <- ~w(eq gt) do
        f = [%{"scope" => "event", "prop" => "x", "op" => op, "value" => big}]
        assert error(%{"filters" => f}).code == :invalid_input
      end
    end

    test "minute interval only for ranges up to 24 h" do
      assert error(%{"interval" => "minute"}).code == :invalid_input

      assert {:ok, _} =
               Query.compile(
                 ast(%{"interval" => "minute", "date_range" => %{"from" => "-3h"}}),
                 @opts
               )
    end

    test "series, breakdown, filters, buckets, result rows" do
      many = for i <- 1..11, do: %{"event" => "e#{i}"}
      assert error(%{"series" => many}).details.max_series == 10

      assert error(%{"breakdown" => %{"scope" => "event", "prop" => "$os", "limit" => 26}}).details.max_breakdown ==
               25

      f = for _ <- 1..21, do: %{"scope" => "event", "prop" => "p", "op" => "is_set"}
      assert error(%{"filters" => f}).details.max_filters == 20

      assert error(%{"interval" => "hour", "date_range" => %{"from" => "-1000d"}}).details.max_buckets ==
               10_000

      assert error(
               %{
                 "series" => many |> Enum.take(10),
                 "breakdown" => %{"scope" => "event", "prop" => "$os", "limit" => 25}
               },
               limits: %{max_result_rows: 1000}
             ).details.max_result_rows == 1000

      big_list = for i <- 1..1001, do: "v#{i}"
      f = [%{"scope" => "event", "prop" => "p", "op" => "in", "value" => big_list}]
      assert error(%{"filters" => f}).code == :invalid_input

      long_re = [
        %{
          "scope" => "event",
          "prop" => "p",
          "op" => "regex",
          "value" => String.duplicate("a", 300)
        }
      ]

      assert error(%{"filters" => long_re}).code == :invalid_input
    end

    test "unsupported or inconsistent shapes" do
      assert error(%{"series" => [%{"event" => "a", "math" => "sum"}]}).code == :invalid_input

      assert error(%{"series" => [%{"event" => "a", "math" => "total", "prop" => "x"}]}).code ==
               :invalid_input

      assert error(%{"series" => [%{"event" => "a", "math" => "wau"}], "interval" => "week"}).code ==
               :invalid_input

      assert error(%{"formula" => "A / B"}).code == :invalid_input
      assert error(%{"formula" => "A +"}).code == :invalid_input

      assert error(%{
               "sampling" => 0.1,
               "series" => [%{"event" => "a", "math" => "unique_users"}]
             }).code == :invalid_input

      assert error(%{"kind" => "funnel"}).code == :invalid_input
      assert error(%{"bogus" => 1}).code == :invalid_input

      assert error(%{
               "series" => [
                 %{
                   "event" => "a",
                   "filters" => [%{"scope" => "kv", "prop" => "x", "op" => "is_set"}]
                 }
               ]
             }).code == :invalid_input

      bad_tz = error(%{"date_range" => %{"from" => "-7d", "timezone" => "Europe/Rome'; --"}})
      assert bad_tz.code == :invalid_input
    end

    test "env and identifiers are validated" do
      assert {:error, %Ket.Error{code: :invalid_id}} =
               Query.compile(ast(), env_id: "nope", now: @opts[:now])

      assert {:error, %Ket.Error{}} = Query.compile(ast(), @opts ++ [database: "ket; DROP"])
      assert {:error, %Ket.Error{}} = Query.compile(ast(), @opts ++ [canon_fn: "f(); --"])
      assert {:error, %Ket.Error{code: :input_required}} = Query.compile(ast(), now: @opts[:now])
    end
  end

  test "env ids accept the env_ prefix form" do
    id = Ket.ID.encode("env", <<0::120, 0xE1>>)
    {:ok, [c]} = Query.compile(ast(), env_id: id, now: @opts[:now])
    assert c.params["env"] == @env
  end

  test "formulas" do
    alias Ket.Query.Formula
    {:ok, f} = Formula.parse("(A + 2) * B / -C")
    assert Formula.eval(f, %{"A" => 1, "B" => 6, "C" => 3}) == -6.0
    assert Formula.eval(f, %{"A" => 1, "B" => 6, "C" => 0}) == nil
    assert Formula.eval(f, %{"A" => nil, "B" => 6, "C" => 1}) == nil
    assert {:error, _} = Formula.parse("A $ B")
    assert {:error, _} = Formula.parse("(A")
    assert {:error, _} = Formula.parse("A B")
    # a float overflow is unknown, like a division by zero
    {:ok, f} = Formula.parse("A * A + 1e308 * 10")
    assert Formula.eval(f, %{"A" => 1.0e300}) == nil
  end
end
