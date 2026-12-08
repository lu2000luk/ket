defmodule Ket.AdSpend.ExplorerGoldenTest do
  # golden SQL of attribution.compare and attribution.paths (22 §10.5, #541) on every dialect: Doris is proven only
  # here
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.AdSpend.Goals
  alias Ket.Query.AdSpend, as: Q
  alias Ket.Test.Golden

  @opts [
    env_id: "00000000-0000-0000-0000-0000000000e1",
    now: ~U[2026-05-03 00:00:00Z],
    op: "attribution.compare"
  ]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "Europe/Rome"}

  @event %{"name" => "Purchase", "event" => "purchase", "value_property" => "revenue"}
  @table %{
    "name" => "Orders",
    "table" => "events",
    "columns" => %{"timestamp" => "ts", "user_id" => "user_id", "utm_source" => "utm_source"},
    "where" => [%{"column" => "event", "op" => "eq", "value" => "order"}]
  }

  defp compile(goal, kinds, over) do
    params = %{"date_range" => @range, "exclude_test_accounts" => true}

    with {:ok, q, prep, ctx} <- Q.prepare(params, @opts) do
      {:ok, [g]} = Goals.cast([goal], min: 1)
      g = Map.put(g, :count, Map.get(over, :count, "unique"))

      opts =
        Map.merge(
          %{
            goals: [Goals.compile(g, 0, [])],
            lookback: 30,
            half_life: 7,
            fx: %{"USD" => 1.0},
            dim: "channel",
            exclude_direct: true,
            include_unattributed: false,
            lengths: [1, 2, 3, 4, 5],
            limit: 100
          },
          over
        )

      Q.compile(q, prep, ctx, :current, opts, kinds)
    end
  end

  @compare ~w(explorer_compare explorer_influence explorer_visitors explorer_caps)a

  test "attribution.compare per group_by, direct and goal kind" do
    for {goal, over} <- [
          {@event, %{}},
          {@event, %{dim: "channel_source", exclude_direct: false}},
          {@event, %{dim: "campaign", count: "total"}},
          {@table, %{dim: "source"}}
        ] do
      [_, _, _, _] =
        Golden.check!("attribution_explorer", {:compare, goal["name"], over}, fn ->
          compile(goal, @compare, over)
        end)
    end
  end

  test "attribution.paths: lengths, repeats and unattributed" do
    for over <- [
          %{},
          %{lengths: [1, 5], count: "total"},
          %{
            dim: "source",
            include_unattributed: true,
            exclude_direct: false,
            lengths: [2],
            limit: 10
          }
        ] do
      [_, _] =
        Golden.check!("attribution_explorer", {:paths, over}, fn ->
          compile(@event, ~w(explorer_paths explorer_caps)a, over)
        end)
    end
  end
end
