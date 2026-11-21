defmodule Ket.Revenue.MoneyTest do
  use ExUnit.Case, async: true

  alias Ket.Revenue.{Countries, Money, Stripe}

  test "minor units, Google money, MRR normalization and ISO periods" do
    assert Money.from_minor(1999, "usd") == 19_990_000
    assert Money.from_minor(500, "JPY") == 500_000_000
    assert Money.from_minor(1250, "KWD") == 1_250_000
    assert Money.from_minor(nil, "USD") == 0
    assert Money.from_units("4", 990_000_000) == 4_990_000
    assert Money.from_units(12, nil) == 12_000_000
    assert Money.from_units("x", 1) == 0

    assert Money.monthly(120_000_000, "year") == 10_000_000
    assert Money.monthly(30_000_000, "month", 3) == 10_000_000
    assert Money.monthly(3_000_000, "week") == 13_000_000
    assert Money.monthly(1_000_000, "day") == 30_416_666
    assert Money.monthly(5_000_000, "one_time") == 0

    assert Money.period("P1M") == {"month", 1}
    assert Money.period("P3M") == {"month", 3}
    assert Money.period("P1Y") == {"year", 1}
    assert Money.period("P14D") == {"week", 2}
    assert Money.period("P3D") == {"day", 3}
    assert Money.period("1M") == nil

    day = 86_400_000
    assert Money.infer_period(0, 30 * day) == {"month", 1}
    assert Money.infer_period(0, 365 * day) == {"year", 1}
    assert Money.infer_period(0, 7 * day) == {"week", 1}
    assert Money.infer_period(5, 5) == nil
  end

  test "FX: overrides, the built-in table through USD, unknown currencies" do
    assert Money.convert(10_000_000, "EUR", "USD", %{"EUR" => 1.25}) == {:ok, 12_500_000}
    assert Money.convert(10_000_000, "USD", "USD", %{}) == {:ok, 10_000_000}
    assert {:ok, v} = Money.convert(1_000_000, "EUR", "GBP", %{})
    assert v == round(1_000_000 * 1.16 / 1.33)
    assert Money.convert(1_000_000, "XXX", "USD", %{}) == :missing
    assert Money.convert(0, "XXX", "USD", %{}) == {:ok, 0}
  end

  test "countries" do
    assert Countries.alpha2("USA") == "US"
    assert Countries.alpha2("deu") == "DE"
    assert Countries.alpha2("it") == "IT"
    assert Countries.alpha2("ZZZ") == ""
    assert Countries.alpha2(nil) == ""
  end

  test "Stripe MRR: quantity, discounts, statuses, both invoice shapes" do
    src = %Ket.Revenue.Source{id: "rev_x", config: %{}, api_key: nil}

    sub = fn status, extra ->
      %{
        "id" => "evt_1",
        "type" => "customer.subscription.created",
        "created" => 1_767_225_600,
        "data" => %{
          "object" =>
            Map.merge(
              %{
                "id" => "sub_1",
                "customer" => "cus_1",
                "status" => status,
                "currency" => "usd",
                "items" => %{
                  "data" => [
                    %{
                      "quantity" => 3,
                      "price" => %{
                        "id" => "p",
                        "currency" => "usd",
                        "unit_amount" => 1000,
                        "product" => "prod",
                        "recurring" => %{"interval" => "month", "interval_count" => 1}
                      }
                    }
                  ]
                }
              },
              extra
            )
        }
      }
    end

    mrr = fn evt -> hd(Stripe.normalize(src, evt).events).mrr_micros end
    assert mrr.(sub.("active", %{})) == 30_000_000
    assert mrr.(sub.("past_due", %{})) == 30_000_000
    assert mrr.(sub.("trialing", %{})) == 0
    assert mrr.(sub.("incomplete", %{})) == 0

    assert mrr.(sub.("active", %{"discount" => %{"coupon" => %{"percent_off" => 25}}})) ==
             22_500_000

    assert mrr.(
             sub.("active", %{
               "discount" => %{"coupon" => %{"amount_off" => 500, "currency" => "usd"}}
             })
           ) == 25_000_000

    assert hd(Stripe.normalize(src, sub.("trialing", %{})).events).kind == "trial_start"

    # 2025 "basil" invoice shape: parent.subscription_details and line.pricing.price_details
    inv = %{
      "id" => "evt_2",
      "type" => "invoice.paid",
      "created" => 1_767_225_600,
      "data" => %{
        "object" => %{
          "id" => "in_1",
          "customer" => "cus_1",
          "amount_paid" => 1500,
          "currency" => "eur",
          "billing_reason" => "subscription_cycle",
          "parent" => %{
            "subscription_details" => %{
              "subscription" => "sub_9",
              "metadata" => %{"ket_user_id" => "u9"}
            }
          },
          "lines" => %{
            "data" => [
              %{"pricing" => %{"price_details" => %{"price" => "price_9", "product" => "prod_9"}}}
            ]
          }
        }
      }
    }

    [e] = Stripe.normalize(src, inv).events

    assert {e.kind, e.subscription_id, e.app_user_id, e.product, e.amount_micros, e.currency} ==
             {"renewal", "sub_9", "u9", "prod_9", 15_000_000, "EUR"}

    assert Stripe.normalize(src, %{"type" => "ping"}).events == []
  end
end
