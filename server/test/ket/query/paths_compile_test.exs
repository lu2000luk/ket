defmodule Ket.Query.PathsCompileTest do
  # Structural asserts on the compiled paths statement and its validation. No ClickHouse needed.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]

  defp ast(over) do
    Map.merge(%{"kind" => "paths", "date_range" => %{"from" => "-7d"}}, over)
  end

  defp compile!(over \\ %{}) do
    {:ok, [c]} =
      Golden.check!("paths", {ast(over), @opts}, fn -> Query.compile(ast(over), @opts) end)

    c
  end

  defp error(over) do
    {:error, %Ket.Error{code: :invalid_input} = e} = Query.compile(ast(over), @opts)
    e
  end

  test "scoped by env, raw events, bounded per session, defaults filled" do
    c = compile!()
    assert c.kind == :paths and c.plans == [:raw]
    assert c.params["env"] == @env
    assert c.sql =~ "env_id = {env:UUID}"
    assert c.sql =~ "ket_canon(user_id)"
    assert c.sql =~ "groupArraySorted(1000)"
    # consecutive repeats collapse to their first event
    assert c.sql =~ "x.2 != a0[i - 1].2"
    assert c.sql =~ "arraySlice(c, 1, 5)"
    assert c.sql =~ "rk <= 50"
    assert c.sql =~ "is_bot = 0"
    refute c.sql =~ @env
    refute c.sql =~ "SAMPLE"
    assert compile!(%{"sampling" => 0.1}).sql =~ "events SAMPLE 0.1"
  end

  test "types pick the node expressions" do
    sql = compile!(%{"paths" => %{"types" => ["page"]}}).sql
    assert sql =~ "concat('p:', pathname)"
    refute sql =~ "concat('e:'"
    refute sql =~ "concat('s:'"
  end

  test "anchors are bound params; steps and edge limit are validated literals" do
    evil = "x'); DROP TABLE events; --"

    c =
      compile!(%{
        "paths" => %{
          "start" => %{"type" => "event", "name" => evil},
          "end" => %{"type" => "page", "name" => "/b"},
          "steps" => 20,
          "edge_limit" => 3
        }
      })

    refute c.sql =~ "DROP"
    assert ("e:" <> evil) in Map.values(c.params)
    assert "p:/b" in Map.values(c.params)
    assert c.sql =~ "arraySlice(c, 1, 20)" and c.sql =~ "rk <= 3"
    # end only: the last steps up to the end
    assert compile!(%{"paths" => %{"end" => %{"type" => "event", "name" => "b"}}}).sql =~
             "length(c)) - 4"
  end

  test "paths-only checks" do
    assert error(%{"series" => [%{"event" => "a"}]}).message =~ "no series"
    assert error(%{"breakdown" => %{"scope" => "event", "prop" => "$os"}})
    assert error(%{"compare" => "previous_period"})
    assert error(%{"formula" => "A"})
    assert error(%{"paths" => %{"steps" => 21}})
    assert error(%{"paths" => %{"steps" => 1}})
    assert error(%{"paths" => %{"edge_limit" => 51}})
    assert error(%{"paths" => %{"types" => []}})
    assert error(%{"paths" => %{"types" => ["click"]}})
    assert error(%{"paths" => %{"start" => %{"type" => "page"}}})

    assert error(%{
             "paths" => %{"types" => ["event"], "start" => %{"type" => "page", "name" => "/"}}
           }).message =~ "included type"

    pt = %{"type" => "event", "name" => "a"}
    assert error(%{"paths" => %{"start" => pt, "end" => pt}}).message =~ "differ"
  end

  test "other kinds still need series" do
    assert {:error, %Ket.Error{code: :invalid_input, message: "series is required"}} =
             Query.compile(%{"kind" => "trends", "date_range" => %{"from" => "-7d"}}, @opts)
  end
end
