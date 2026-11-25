defmodule Ket.Query.RetentionCompileTest do
  # Structural asserts on the compiled retention statement and its validation. No ClickHouse needed.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]

  defp ast(over) do
    Map.merge(
      %{
        "kind" => "retention",
        "date_range" => %{"from" => "-30d", "timezone" => "Europe/Rome"},
        "interval" => "week",
        "series" => [%{"event" => "signup"}, %{"event" => "buy"}]
      },
      over
    )
  end

  defp compile!(over \\ %{}) do
    {:ok, [c]} =
      Golden.check!("retention", {ast(over), @opts}, fn -> Query.compile(ast(over), @opts) end)

    c
  end

  defp error(over) do
    {:error, %Ket.Error{code: :invalid_input} = e} = Query.compile(ast(over), @opts)
    e
  end

  test "scoped by env, raw events, canonical users, defaults filled" do
    c = compile!()
    assert c.kind == :retention and c.plans == [:raw] and c.interval == "week"
    assert c.params["env"] == @env
    assert c.sql =~ "env_id = {env:UUID}"
    assert c.sql =~ "ket_canon(user_id)"
    assert c.sql =~ "minIf(ts"
    assert c.sql =~ "range(8)"
    # return periods are a bitmap; first_time reads only the range (02 §10.3)
    assert c.sql =~ "bitmapContains(rets"
    refute c.sql =~ "has(rets"
    assert c.sql =~ "ts >= from_ts AND ts < ret_to"
    refute c.sql =~ @env
    assert compile!(%{"retention" => %{"type" => "recurring", "periods" => 3}}).sql =~ "range(3)"
  end

  test "event names and filter values are bound params; hostile property names are rejected" do
    evil = "x'); DROP TABLE events; --"

    c =
      compile!(%{
        "series" => [
          %{
            "event" => evil,
            "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]
          },
          %{
            "event" => "b",
            "filters" => [%{"scope" => "user", "prop" => evil, "op" => "eq", "value" => evil}]
          }
        ],
        "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "in", "value" => [evil]}]
      })

    refute c.sql =~ "DROP"
    refute c.sql =~ "x'"
    assert evil in Map.values(c.params)

    error(%{
      "series" => [
        %{
          "event" => "a",
          "filters" => [%{"scope" => "event", "prop" => "a`) --", "op" => "is_set"}]
        }
      ]
    })
  end

  test "retention-only limits" do
    assert error(%{"retention" => %{"periods" => 101}})
    assert error(%{"retention" => %{"periods" => 0}})
    assert error(%{"retention" => %{"type" => "sometimes"}})
    assert error(%{"retention" => %{"bogus" => 1}})
    assert error(%{"series" => [%{"event" => "a"}, %{"event" => "b"}, %{"event" => "c"}]})
    assert error(%{"series" => [%{"event" => "a", "math" => "dau"}]})
    assert error(%{"retention" => %{"brackets" => [50, 51]}}).message =~ "at most 100"
    assert error(%{"retention" => %{"brackets" => [0]}})
    assert error(%{"compare" => "previous_period"})
    assert error(%{"sampling" => 0.1})
    assert error(%{"interval" => "minute"}).message =~ "24 hours"
    assert error(%{"date_range" => %{"from" => "-5y"}}).message =~ "date range"
  end
end
