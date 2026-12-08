defmodule Ket.AdSpend.ReportGoldenTest do
  # golden SQL of ad_spend.report's statements (22 §10.1-§10.4, #423) on every dialect: Doris is proven only here
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.AdSpend.{Goals, Report}
  alias Ket.Query.AdSpend, as: Q
  alias Ket.Query.Validate
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-05-03 00:00:00Z], op: "ad_spend.report"]
  @range %{"from" => "2026-05-01", "to" => "2026-05-02", "timezone" => "Europe/Rome"}
  @fx %{"EUR" => 1.1, "GBP" => 1.27, "USD" => 1.0}

  @goals [
    %{
      "name" => "Purchase",
      "event" => "purchase",
      "revenue" => true,
      "currency_property" => "currency"
    },
    %{
      "name" => "Signup",
      "event" => "signup",
      "customer" => true,
      "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}]
    },
    %{
      "name" => "Trial",
      "event" => "trial",
      "count" => "unique",
      "currency" => "EUR",
      "value_property" => "amount"
    },
    %{
      "name" => "Orders",
      "table" => "events",
      "columns" => %{
        "timestamp" => "ts",
        "user_id" => "user_id",
        "utm_campaign" => "utm_campaign"
      },
      "where" => [
        %{"column" => "event", "op" => "eq", "value" => "order"},
        %{"column" => "pathname", "op" => "nin", "value" => ["/test"]}
      ]
    },
    %{
      "name" => "Leads",
      "table" => "events",
      "columns" => %{"timestamp" => "ts", "distinct_id" => "distinct_id", "currency" => "host"},
      "where" => [%{"column" => "retention_days", "op" => "gte", "value" => 30}]
    },
    %{
      "name" => "Offline",
      "table" => "events",
      "count" => "unique",
      "columns" => %{
        "timestamp" => "ts",
        "utm_source" => "utm_source",
        "utm_medium" => "utm_medium"
      },
      "where" => [%{"column" => "event", "op" => "in", "value" => ["call", "visit"]}]
    }
  ]

  defp compile(model, period, filters) do
    params = %{"date_range" => @range, "filters" => filters, "exclude_test_accounts" => true}

    with {:ok, q, prep, ctx} <- Q.prepare(params, @opts) do
      {:ok, goals} = Goals.cast(@goals, min: 1)

      compiled =
        goals
        |> Enum.with_index()
        |> Enum.map(fn {g, i} ->
          {:ok, f} = Report.cast_filters(Map.get(g, :filters, []), "goal filters")
          {:ok, f} = Validate.filters(f, ctx.limits)
          Goals.compile(g, i, f)
        end)

      Q.compile(q, prep, ctx, period, %{goals: compiled, model: model, lookback: 30, fx: @fx})
    end
  end

  test "every model, both periods, event and table goals" do
    for model <- Report.models(), period <- [:current, :previous] do
      [_, _, _, _] =
        Golden.check!("ad_spend", {model, period}, fn -> compile(model, period, []) end)
    end
  end

  test "report filters" do
    f = [%{"scope" => "event", "prop" => "$browser", "op" => "eq", "value" => "Firefox"}]

    [_, _, _, _] =
      Golden.check!("ad_spend", {:filters, f}, fn -> compile("last_non_direct", :current, f) end)
  end

  test "revenue_events (the add_goal fix of #544)" do
    params = %{"date_range" => @range}

    Golden.check!("ad_spend", :revenue_events, fn ->
      with {:ok, q, prep, ctx} <- Q.prepare(params, @opts),
           do: Q.compile(q, prep, ctx, :current, %{}, [:revenue_events])
    end)
  end
end
