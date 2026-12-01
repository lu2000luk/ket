defmodule Ket.Query.StickinessLifecycleCompileTest do
  # Structural asserts on the compiled stickiness and lifecycle statements and their validation. No ClickHouse.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]

  defp ast(kind, over) do
    Map.merge(
      %{
        "kind" => kind,
        "date_range" => %{"from" => "-30d", "timezone" => "Europe/Rome"},
        "series" => [%{"event" => "open"}]
      },
      over
    )
  end

  defp compile!(kind, over) do
    {:ok, [c]} =
      Golden.check!("stickiness_lifecycle", {ast(kind, over), @opts}, fn ->
        Query.compile(ast(kind, over), @opts)
      end)

    c
  end

  defp error(kind, over) do
    {:error, %Ket.Error{code: :invalid_input} = e} = Query.compile(ast(kind, over), @opts)
    e
  end

  test "stickiness: env scoped, canonical users, one branch per series" do
    c = compile!("stickiness", %{"series" => [%{"event" => "a"}, %{"event" => "b"}]})
    assert c.kind == :stickiness and c.plans == [:raw, :raw] and c.interval == "day"
    assert c.params["env"] == @env
    assert c.sql =~ "env_id = {env:UUID}"
    assert c.sql =~ "uniqExact(toStartOfDay(ts, {tz:String}))"
    assert c.sql =~ "ket_canon(user_id)"
    assert c.sql =~ "UNION ALL"
    refute c.sql =~ @env
  end

  test "lifecycle: reads one window before the range and first_seen from users, both env scoped" do
    c = compile!("lifecycle", %{"interval" => "week"})
    assert c.kind == :lifecycle and c.plans == [:raw] and c.interval == "week"
    assert c.sql =~ "ts >= read_from AND ts < to_ts"
    assert c.sql =~ "from_fill - INTERVAL 1 WEEK AS read_from"
    assert c.sql =~ ~r/FROM ket\.users\s+WHERE env_id = \{env:UUID\}/
    assert length(Regex.scan(~r/env_id = \{env:UUID\}/, c.sql)) == 2
    refute c.sql =~ @env
  end

  test "event names and filter values are bound params" do
    evil = "x'); DROP TABLE events; --"
    f = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]

    for kind <- ~w(stickiness lifecycle) do
      c = compile!(kind, %{"series" => [%{"event" => evil, "filters" => f}], "filters" => f})
      refute c.sql =~ "DROP"
      assert evil in Map.values(c.params)
    end
  end

  test "kind-only limits" do
    for kind <- ~w(stickiness lifecycle) do
      assert error(kind, %{"series" => [%{"event" => "a", "math" => "dau"}]})
      assert error(kind, %{"series" => [%{"event" => "a", "math" => "sum", "prop" => "n"}]})
      assert error(kind, %{"sampling" => 0.1})
      assert error(kind, %{"formula" => "A"})
      assert error(kind, %{"interval" => "minute"}).message =~ "24 hours"
    end

    assert error("lifecycle", %{"series" => [%{"event" => "a"}, %{"event" => "b"}]}).message =~
             "exactly one"

    assert error("lifecycle", %{"breakdown" => %{"scope" => "event", "prop" => "$os"}}).message =~
             "scope user only"

    assert error("stickiness", %{"compare_to" => "-1x"}).message =~ "relative amount"
  end
end
