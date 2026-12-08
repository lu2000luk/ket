defmodule Ket.FakeIdP do
  @moduledoc """
  An OpenID Connect provider for SSO tests (08 §9.3), answering `Ket.Accounts.OIDC`'s HTTP calls in process
  (`config :ket, Ket.Accounts.SSO, http: Ket.FakeIdP`): discovery, JWKS and the token endpoint. The test plays the
  browser: `authorize/2` takes the authorization URL Ket redirected to and the user's claims, and answers the code
  the IdP would put on the redirect. The token endpoint checks the client (basic auth), the redirect URI, the code
  (single use) and PKCE (S256) like a real IdP, then signs the ID token (RS256) with the issuer's key.

  `start/1` (via `start_supervised!`) keeps the state in an Agent; `put/2` overrides ID token fields per test
  (`aud`, `iss`, `exp`, `nonce`, `alg: "none"`, `kid`, ...).
  """
  use Agent
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  @issuer "https://idp.example.test"

  def issuer, do: @issuer

  def start_link(opts) do
    priv = :public_key.generate_key({:rsa, 2048, 65_537})

    Agent.start_link(
      fn ->
        %{
          key: priv,
          client_id: Keyword.get(opts, :client_id, "ket-client"),
          client_secret: Keyword.get(opts, :client_secret, "s3cret"),
          codes: %{},
          overrides: %{},
          token_requests: 0
        }
      end,
      name: __MODULE__
    )
  end

  @doc "ID token overrides for the next exchanges."
  def put(key, value), do: Agent.update(__MODULE__, &put_in(&1, [:overrides, key], value))

  @doc "How many token requests reached the IdP."
  def token_requests, do: Agent.get(__MODULE__, & &1.token_requests)

  @doc "The user signs in at the IdP: a code for the authorization URL's request, carrying `claims`."
  def authorize(url, claims) do
    q = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    code = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    Agent.update(__MODULE__, fn st ->
      put_in(st, [:codes, code], %{
        claims: claims,
        nonce: q["nonce"],
        challenge: q["code_challenge"],
        method: q["code_challenge_method"],
        redirect_uri: q["redirect_uri"],
        client_id: q["client_id"]
      })
    end)

    {code, q}
  end

  # -- Ket.Egress-shaped request/5 --------------------------------------------------------------------------------

  def request("GET", @issuer <> "/.well-known/openid-configuration", _h, _b, _o) do
    ok(%{
      issuer: @issuer,
      authorization_endpoint: @issuer <> "/authorize",
      token_endpoint: @issuer <> "/token",
      jwks_uri: @issuer <> "/jwks",
      id_token_signing_alg_values_supported: ["RS256"]
    })
  end

  def request("GET", @issuer <> "/jwks", _h, _b, _o) do
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = Agent.get(__MODULE__, & &1.key)
    ok(%{keys: [%{kty: "RSA", kid: "k1", use: "sig", alg: "RS256", n: b64u(n), e: b64u(e)}]})
  end

  def request("POST", @issuer <> "/token", headers, body, _o) do
    form = URI.decode_query(IO.iodata_to_binary(body))

    st =
      Agent.get_and_update(__MODULE__, &{&1, Map.update!(&1, :token_requests, fn n -> n + 1 end)})

    grant = st.codes[form["code"]]
    Agent.update(__MODULE__, &update_in(&1, [:codes], fn c -> Map.delete(c, form["code"]) end))

    cond do
      basic(headers) != {st.client_id, st.client_secret} ->
        error("invalid_client")

      grant == nil ->
        error("invalid_grant")

      grant.redirect_uri != form["redirect_uri"] ->
        error("invalid_grant")

      grant.method != "S256" or pkce(form["code_verifier"]) != grant.challenge ->
        error("invalid_grant")

      true ->
        ok(%{access_token: "at", token_type: "Bearer", id_token: id_token(st, grant)})
    end
  end

  def request(_m, _url, _h, _b, _o), do: {:ok, %{status: 404, headers: [], body: "{}"}}

  defp id_token(st, grant) do
    now = System.os_time(:second)

    claims =
      %{
        "iss" => @issuer,
        "aud" => st.client_id,
        "sub" => grant.claims["sub"] || "user-1",
        "iat" => now,
        "exp" => now + 300,
        "nonce" => grant.nonce
      }
      |> Map.merge(grant.claims)
      |> Map.merge(
        Map.drop(st.overrides, [:alg, :kid])
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
      )

    sign(claims, st.key, Map.get(st.overrides, :alg, "RS256"), Map.get(st.overrides, :kid, "k1"))
  end

  @doc "A compact JWS of `claims` (RS256 with `key`, or unsigned for `alg: none`)."
  def sign(claims, key, alg \\ "RS256", kid \\ "k1") do
    input = enc(%{alg: alg, typ: "JWT", kid: kid}) <> "." <> enc(claims)

    sig =
      case alg do
        "none" -> ""
        _ -> Base.url_encode64(:public_key.sign(input, :sha256, key), padding: false)
      end

    input <> "." <> sig
  end

  defp basic(headers) do
    with {_, "Basic " <> v} <- List.keyfind(headers, "authorization", 0),
         {:ok, pair} <- Base.decode64(v),
         [id, secret] <- String.split(pair, ":", parts: 2) do
      {URI.decode_www_form(id), URI.decode_www_form(secret)}
    else
      _ -> nil
    end
  end

  defp pkce(nil), do: nil
  defp pkce(v), do: Base.url_encode64(:crypto.hash(:sha256, v), padding: false)

  defp b64u(int), do: int |> :binary.encode_unsigned() |> Base.url_encode64(padding: false)
  defp enc(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp ok(body), do: {:ok, %{status: 200, headers: [], body: Jason.encode!(body)}}
  defp error(e), do: {:ok, %{status: 400, headers: [], body: Jason.encode!(%{error: e})}}
end
