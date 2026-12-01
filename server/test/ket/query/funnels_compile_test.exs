defmodule Ket.Query.FunnelsCompileTest do
  # Structural asserts on compiled funnels: tenant scoping, bound params, injection safety, validation and
  # limits. No ClickHouse needed.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]

  defp ast(over) do
    Map.merge(
      %{
        "kind" => "funnel",
        "date_range" => %{"from" => "-30d", "to" => nil, "timezone" => "Europe/Rome"},
        "series" => [%{"event" => "a"}, %{"event" => "b"}]
      },
      over
    )
  end

  defp compile!(over \\ %{}) do
    {:ok, [c | _]} =
      Golden.check!("funnels", {ast(over), @opts}, fn -> Query.compile(ast(over), @opts) end)

    c
  end

  defp error(over) do
    {:error, %Ket.Error{code: :invalid_input} = e} = Query.compile(ast(over), @opts)
    e.message
  end

  test "scoped by env_id as a bound param; default window 14 days, ordered" do
    c = compile!()
    assert c.kind == :funnel
    assert c.params["env"] == @env
    assert c.sql =~ "env_id = {env:UUID}"
    refute c.sql =~ @env
    assert c.sql =~ "toIntervalMillisecond(#{14 * 86_400_000})"
    assert c.sql =~ "arrayFold"
    assert c.sql =~ "event IN ("
    assert c.settings[:readonly] == 2
    assert c.settings[:max_memory_usage] == 2_000_000_000
  end

  test "window units: month is 30 days, minute works; strict reads every event, unordered uses minIf" do
    c = compile!(%{"funnel" => %{"window" => %{"value" => 2, "unit" => "month"}}})
    assert c.sql =~ "toIntervalMillisecond(#{2 * 30 * 86_400_000})"

    c = compile!(%{"funnel" => %{"window" => %{"value" => 5, "unit" => "minute"}}})
    assert c.sql =~ "toIntervalMillisecond(300000)"

    strict = compile!(%{"funnel" => %{"order" => "strict"}}).sql
    refute strict =~ "event IN ("
    # bounded: only entering users are read, and runs of non-step events collapse to one
    assert strict =~ "ket_canon(user_id) IN (SELECT ket_canon(user_id)"
    assert strict =~ "lagInFrame(m, 1, 0)"
    assert compile!(%{"funnel" => %{"order" => "unordered"}}).sql =~ "minIf("
  end

  test "event names, filter values and exclusions are bound params, never SQL text" do
    evil = "x'); DROP TABLE events; --"
    f = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]

    c =
      compile!(%{
        "series" => [%{"event" => evil, "filters" => f}, %{"event" => "b"}],
        "filters" => [%{"scope" => "user", "prop" => evil, "op" => "in", "value" => [evil]}],
        "breakdown" => %{"scope" => "user", "prop" => evil},
        "funnel" => %{"exclusions" => [%{"event" => evil, "filters" => f}]}
      })

    refute c.sql =~ "DROP"
    refute c.sql =~ "x'"
    assert evil in Map.values(c.params)
    assert [evil] in Map.values(c.params)
  end

  test "breakdown property names are whitelisted and escaped" do
    c = compile!(%{"breakdown" => %{"scope" => "event", "prop" => "a.b"}})
    assert c.sql =~ "properties.`a%2Eb`"

    assert error(%{"breakdown" => %{"scope" => "event", "prop" => "a`) OR 1=1 --"}}) =~
             "invalid property name"
  end

  test "validation" do
    assert error(%{"series" => [%{"event" => "a"}]}) =~ "at least 2 steps"

    assert error(%{"series" => [%{"event" => "a"}, %{"event" => "b", "math" => "dau"}]}) =~
             "no math"

    assert error(%{"formula" => "A / B"}) =~ "no formula"

    assert error(%{"funnel" => %{"window" => %{"value" => 1200, "unit" => "day"}}}) =~
             "window over"

    assert error(%{"funnel" => %{"window" => %{"value" => 0, "unit" => "day"}}}) =~ "invalid"

    assert error(%{"funnel" => %{"window" => %{"value" => 1, "unit" => "fortnight"}}}) =~
             "invalid"

    assert error(%{"funnel" => %{"order" => "random"}}) =~ "invalid"

    assert error(%{
             "funnel" => %{
               "exclusions" => [%{"event" => "x", "from_step" => 1, "to_step" => 1}]
             }
           }) =~ "from_step < to_step"

    assert error(%{"funnel" => %{"exclusions" => [%{"event" => "x", "to_step" => 2}]}}) =~
             "to_step < 2"

    assert error(%{
             "funnel" => %{"order" => "unordered", "exclusions" => [%{"event" => "x"}]}
           }) =~ "no exclusions"

    assert error(%{
             "funnel" => %{
               "exclusions" => [
                 %{
                   "event" => "x",
                   "filters" => [
                     %{"scope" => "event", "prop" => "p", "op" => "gt", "value" => "x"}
                   ]
                 }
               ]
             }
           }) =~ "number"
  end

  test "limits: steps, exclusions, filters" do
    steps = for i <- 1..11, do: %{"event" => "e#{i}"}
    assert error(%{"series" => steps}) =~ "more than 10 series"

    ex = for _ <- 1..11, do: %{"event" => "x"}
    assert error(%{"funnel" => %{"exclusions" => ex}}) =~ "more than 10 exclusions"

    fs = for _ <- 1..21, do: %{"scope" => "event", "prop" => "p", "op" => "is_set"}

    assert error(%{"funnel" => %{"exclusions" => [%{"event" => "x", "filters" => fs}]}}) =~
             "more than 20 filters"

    # a long range with a wide breakdown is fine: funnels have no buckets
    assert %{} =
             compile!(%{
               "date_range" => %{"from" => "-1000d"},
               "breakdown" => %{"scope" => "event", "prop" => "plan", "limit" => 25}
             })
  end

  test "compare compiles two periods" do
    {:ok, [cur, prev]} = Query.compile(ast(%{"compare" => "previous_period"}), @opts)
    assert {cur.period, prev.period} == {:current, :previous}
  end
end
