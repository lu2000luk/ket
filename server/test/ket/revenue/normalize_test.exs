defmodule Ket.Revenue.NormalizeTest do
  # Provider normalization and push auth without ClickHouse (review 6 regressions). The app env and the Play JWKS
  # cache are node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.Revenue.{AppStore, JWS, Play, Source, Stripe, Subscription}
  alias Ket.RevenueFakes, as: Fake

  setup do
    old = Application.get_env(:ket, Ket.Revenue)
    Application.put_env(:ket, Ket.Revenue, http: Fake)
    Play.reset_jwks()

    on_exit(fn ->
      if old,
        do: Application.put_env(:ket, Ket.Revenue, old),
        else: Application.delete_env(:ket, Ket.Revenue)

      Application.delete_env(:ket, :revenue_test_stripe)
      Play.reset_jwks()
    end)

    %{src: %Source{id: "rev_x", provider: :stripe, config: %{}, api_key: nil}}
  end

  test "Stripe charge.refunded without `refunds` (API 2022-11-15+) is keyed by refund id when the API is there",
       %{src: src} do
    evt = Fake.fixture("stripe/b05_charge_refunded.json")

    # no API key (so no backfill to collide with): one row for the increase of amount_refunded
    assert [%{key: "stripe:chr:ch_B2:2000", amount_micros: -20_000_000}] =
             Stripe.normalize(src, evt).events

    Application.put_env(:ket, :revenue_test_stripe, %{
      "/v1/refunds?charge=ch_B2&limit=100" => %{
        "data" => [
          %{
            "id" => "re_B2",
            "amount" => 2000,
            "status" => "succeeded",
            "created" => 1_772_323_200
          }
        ],
        "has_more" => false
      }
    })

    # the same key as the backfill's /v1/refunds row, so FINAL keeps one
    keyed = %{src | api_key: "rk_test_aaaaaaaaaaaa"}

    assert [%{key: "stripe:re:re_B2", amount_micros: -20_000_000}] =
             Stripe.normalize(keyed, evt).events

    # the API down: an error (the job retries), never the amount_refunded row the backfill would double
    Application.put_env(:ket, :revenue_test_stripe, %{})
    assert {:error, {:status, 404}} = Stripe.normalize(keyed, evt)
  end

  test "a sub-cent unit_amount_decimal is multiplied by the quantity before rounding", %{src: src} do
    evt =
      Fake.fixture("stripe/a01_sub_created.json")
      |> update_in(["data", "object", "items", "data"], fn [item] ->
        [
          item
          |> Map.put("quantity", 10_000)
          |> update_in(
            ["price"],
            &Map.merge(&1, %{"unit_amount" => nil, "unit_amount_decimal" => "0.4"})
          )
        ]
      end)

    # 0.4 cents x 10_000 seats = $40 a month, not round(0.4) x 10_000 = 0
    assert [%{mrr_micros: 40_000_000}] = Stripe.normalize(src, evt).events
  end

  test "an App Store x5c of non-strings is malformed, not a crash" do
    h = Base.url_encode64(Jason.encode!(%{"alg" => "ES256", "x5c" => [1, 2]}), padding: false)
    assert {:error, :malformed} = JWS.verify_x5c(h <> ".x.y", [])
  end

  test "a paid Checkout payment with invoice_creation counts once, from its invoice", %{src: src} do
    cs = %{
      "id" => "evt_cs",
      "type" => "checkout.session.completed",
      "created" => 1_772_323_200,
      "data" => %{
        "object" => %{
          "id" => "cs_1",
          "mode" => "payment",
          "payment_status" => "paid",
          "amount_total" => 1500,
          "currency" => "usd",
          "customer" => "cus_1"
        }
      }
    }

    assert [%{kind: "purchase", key: "stripe:cs:cs_1"}] = Stripe.normalize(src, cs).events
    assert Stripe.normalize(src, put_in(cs, ["data", "object", "invoice"], "in_1")).events == []
  end

  test "App Store DID_FAIL_TO_RENEW keeps the MRR through billing retry" do
    src = %Source{id: "rev_a", provider: :app_store, config: %{"bundle_id" => "com.example.app"}}
    tx = Fake.fixture("app_store/i3_did_renew.json")["data"]["signedTransactionInfo"]

    payload = %{
      "notification" => %{
        "notificationType" => "DID_FAIL_TO_RENEW",
        "subtype" => "GRACE_PERIOD",
        "notificationUUID" => "fail-1",
        "signedDate" => tx["expiresDate"] + 1000
      },
      "transaction" => tx
    }

    state = %Subscription{key: "2000000001", mrr_micros: 9_990_000, product: "pro.monthly"}
    n = AppStore.normalize(src, payload, state)
    assert [%{kind: "billing_issue", status: "past_due", has_mrr: false}] = n.events
    assert n.states == []
  end

  test "Play sources need the push identity: any Google account can mint a token for the audience" do
    cfg = %{"package_name" => "com.example.app", "audience" => "https://ket.example/hook"}
    attrs = %{"provider" => "play", "name" => "play", "config" => cfg}

    refute Source.changeset(%Source{}, attrs, :create).valid?

    assert Source.changeset(
             %Source{},
             put_in(attrs, ["config", "service_account_email"], "push@example.com"),
             :create
           ).valid?
  end

  test "a failed Google JWKS fetch backs off like a successful one" do
    Application.put_env(:ket, Ket.Revenue,
      http: Fake,
      urls: %{"google_jwks" => "https://jwks.invalid/certs"}
    )

    Application.put_env(:ket, :revenue_test_pid, self())
    on_exit(fn -> Application.delete_env(:ket, :revenue_test_pid) end)

    src = %Source{id: "rev_p", provider: :play, config: %{"audience" => "a"}}
    jwt = Fake.jwt(Fake.rsa(), "k1", %{"iss" => "https://accounts.google.com"})

    for _ <- 1..3,
        do: assert({:error, _} = Play.verify(src, %{"authorization" => "Bearer " <> jwt}, "{}"))

    assert_received {:http, "GET", "https://jwks.invalid/certs"}
    refute_received {:http, "GET", _}
  end
end
