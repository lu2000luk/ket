defmodule Ket.RevenueFakes do
  @moduledoc false
  # Test doubles of the providers' servers and signers for Ket.Revenue: an HTTP stand-in (Google JWKS and OAuth,
  # Stripe API pages from `Application.get_env(:ket, :revenue_test_stripe)`), a Play Developer API answering from
  # the fixture files, an Apple-like x5c chain and a Google-like OIDC signer. Hand-built from the providers'
  # documentation: no real Apple, Google or Stripe key is involved.
  use Boundary, check: [in: false, out: false]

  @fixtures Path.expand("../fixtures/revenue", __DIR__)
  @ec {:namedCurve, :secp256r1}
  @leaf_oid {1, 2, 840, 113_635, 100, 6, 11, 1}
  @inter_oid {1, 2, 840, 113_635, 100, 6, 2, 1}

  def fixture(path), do: @fixtures |> Path.join(path) |> File.read!() |> Jason.decode!()

  # ---- HTTP ----

  def request(method, url, _headers, _body, _opts) do
    send(Application.get_env(:ket, :revenue_test_pid, self()), {:http, method, url})

    cond do
      String.contains?(url, "oauth2/v3/certs") ->
        ok(%{"keys" => Application.get_env(:ket, :revenue_test_jwks, [])})

      String.contains?(url, "oauth2.googleapis.com/token") ->
        ok(%{"access_token" => "ya29.test", "expires_in" => 3600, "token_type" => "Bearer"})

      String.starts_with?(url, "https://api.stripe.com") ->
        path = String.replace_prefix(url, "https://api.stripe.com", "")

        case Map.fetch(Application.get_env(:ket, :revenue_test_stripe, %{}), path) do
          {:ok, body} -> ok(body)
          :error -> {:ok, %{status: 404, body: ~s({"error":{"type":"invalid_request_error"}})}}
        end

      true ->
        {:ok, %{status: 404, body: "{}"}}
    end
  end

  defp ok(body), do: {:ok, %{status: 200, body: Jason.encode!(body)}}

  # ---- Play Developer API ----

  defmodule Play do
    @moduledoc false
    @behaviour Ket.Revenue.Play.API

    @impl true
    def subscription(_src, "com.example.app", token),
      do: {:ok, Ket.RevenueFakes.fixture("play/api/#{token}.json")}

    def subscription(_src, _pkg, _token), do: {:error, {:status, 404}}

    @impl true
    def product(_src, _pkg, sku),
      do:
        {:ok,
         %{"sku" => sku, "defaultPrice" => %{"priceMicros" => "2990000", "currency" => "USD"}}}

    @impl true
    def product_purchase(_src, _pkg, _sku, token),
      do:
        {:ok,
         %{
           "purchaseTimeMillis" => "1772323200000",
           "purchaseState" => 0,
           "orderId" => "GPA.1111-" <> token,
           "obfuscatedExternalAccountId" => "erin",
           "regionCode" => "IT",
           "quantity" => 1
         }}
  end

  # ---- Apple-like x5c chains ----

  @doc "A root, intermediate and leaf (ES256) with Apple's marker extensions unless `markers: false`."
  def chain(opts \\ []) do
    markers = Keyword.get(opts, :markers, true)
    ext = fn oid -> if markers, do: [{:Extension, oid, false, <<5, 0>>}], else: [] end

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: @ec],
          intermediates: [[key: @ec, extensions: ext.(@inter_oid)]],
          peer: [key: @ec, extensions: ext.(@leaf_oid)]
        },
        client_chain: %{root: [key: @ec], intermediates: [], peer: [key: @ec]}
      })

    s = data.server_config
    [_client_root, inter, root] = s[:cacerts]
    {:ECPrivateKey, der} = s[:key]
    %{root: root, inter: inter, leaf: s[:cert], key: :public_key.der_decode(:ECPrivateKey, der)}
  end

  @doc "An ES256 JWS of `claims` with the chain in `x5c`."
  def jws(chain, claims) do
    x5c = Enum.map([chain.leaf, chain.inter, chain.root], &Base.encode64/1)
    h = b64(Jason.encode!(%{alg: "ES256", x5c: x5c}))
    p = b64(Jason.encode!(claims))
    der = :public_key.sign(h <> "." <> p, :sha256, chain.key)
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    h <> "." <> p <> "." <> b64(<<r::256, s::256>>)
  end

  @doc "The body of an App Store notification fixture, each signed field and the envelope signed with `chain`."
  def apple_body(chain, payload) do
    data = payload["data"]

    data =
      data
      |> Map.put("signedTransactionInfo", jws(chain, data["signedTransactionInfo"]))
      |> Map.put("signedRenewalInfo", jws(chain, data["signedRenewalInfo"]))

    Jason.encode!(%{"signedPayload" => jws(chain, Map.put(payload, "data", data))})
  end

  # ---- Google-like OIDC ----

  def rsa do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    n = elem(key, 2)
    e = elem(key, 3)

    %{
      key: key,
      jwk: %{
        "kty" => "RSA",
        "alg" => "RS256",
        "use" => "sig",
        "n" => b64(:binary.encode_unsigned(n)),
        "e" => b64(:binary.encode_unsigned(e))
      }
    }
  end

  def jwt(%{key: key}, kid, claims) do
    h = b64(Jason.encode!(%{alg: "RS256", kid: kid, typ: "JWT"}))
    p = b64(Jason.encode!(claims))
    h <> "." <> p <> "." <> b64(:public_key.sign(h <> "." <> p, :sha256, key))
  end

  @doc "A Pub/Sub push body around an RTDN fixture (`message_id`, `notification`)."
  def push_body(%{"message_id" => mid, "notification" => n}) do
    Jason.encode!(%{
      "message" => %{
        "attributes" => %{},
        "data" => Base.encode64(Jason.encode!(n)),
        "messageId" => mid,
        "message_id" => mid,
        "publishTime" => "2026-03-01T00:00:00.000Z"
      },
      "subscription" => "projects/example/subscriptions/play-rtdn"
    })
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
end
