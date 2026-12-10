defmodule Ket.Accounts.OIDC do
  @moduledoc """
  The OpenID Connect relying party behind SSO (08 §9.3, #126): authorization code flow with PKCE (S256), `state`
  and `nonce`, over `:public_key` (no JOSE dependency, like `Ket.Revenue.JWS`).

  - `discover/1`: `<issuer>/.well-known/openid-configuration`; its `issuer` must equal the configured one.
  - `authorize_url/2`: the IdP redirect for one sign-in.
  - `exchange/4`: the code for tokens at the token endpoint (`client_secret_basic` or `client_secret_post`, plus
    the PKCE `code_verifier`), then `validate/4` of the ID token.
  - `validate/4` (OIDC Core §3.1.3.7): a JWS with `alg` RS256/RS384/RS512/ES256/ES384 (never `none` or HMAC) whose
    `kid` is in the JWKS (the only key when there is one and no `kid`), signature, `iss` = the issuer, `aud`
    containing the client id (and `azp` = the client id when there are several audiences), `exp` in the future,
    `iat` not in the future and not older than 10 min, `nbf` passed, `nonce` = the sign-in's nonce (60 s leeway on
    the times).

  HTTP goes through `Ket.Egress` (SSRF guard; private addresses allowed, IdPs are often internal) or
  `config :ket, Ket.Accounts.SSO, http: Module` (tests answer from a fake IdP). Discovery and JWKS are fetched
  per sign-in. shortcut: no metadata cache; add one (keyed by issuer, refetch on an unknown kid) if sign-in volume
  ever makes the two GETs matter.
  """

  @leeway 60
  @max_age 600
  @algs %{
    "RS256" => {:rsa, :sha256},
    "RS384" => {:rsa, :sha384},
    "RS512" => {:rsa, :sha512},
    "ES256" => {:ec, :sha256},
    "ES384" => {:ec, :sha384}
  }

  @doc "The provider metadata of `issuer`."
  @spec discover(String.t()) :: {:ok, map()} | {:error, String.t()}
  def discover(issuer) when is_binary(issuer) do
    url = String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

    case get_json(url) do
      {:ok,
       %{
         "issuer" => ^issuer,
         "authorization_endpoint" => a,
         "token_endpoint" => t,
         "jwks_uri" => j
       } = meta}
      when is_binary(a) and is_binary(t) and is_binary(j) ->
        {:ok, meta}

      {:ok, %{"issuer" => other}} ->
        {:error, "the discovery document names issuer #{inspect(other)}, not #{inspect(issuer)}"}

      {:ok, _} ->
        {:error,
         "the discovery document lacks authorization_endpoint, token_endpoint or jwks_uri"}

      {:error, reason} ->
        {:error, "discovery failed: #{reason}"}
    end
  end

  @doc """
  The authorization redirect: `params` holds `client_id`, `redirect_uri`, `scope`, `state`, `nonce`,
  `code_challenge` (S256) and optional `prompt`/`login_hint`.
  """
  @spec authorize_url(map(), map()) :: String.t()
  def authorize_url(%{"authorization_endpoint" => endpoint}, params) do
    query =
      params
      |> Map.merge(%{"response_type" => "code", "code_challenge_method" => "S256"})
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> URI.encode_query()

    sep = if String.contains?(endpoint, "?"), do: "&", else: "?"
    endpoint <> sep <> query
  end

  @doc "A PKCE verifier and its S256 challenge."
  @spec pkce() :: {String.t(), String.t()}
  def pkce do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {verifier, Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)}
  end

  @doc """
  Exchanges `code` and returns the validated ID token claims. `client`: `client_id`, `client_secret`,
  `token_auth` (`client_secret_basic` default, `client_secret_post`), `redirect_uri`, `issuer`.
  """
  @spec exchange(map(), map(), String.t(), %{verifier: String.t(), nonce: String.t()}) ::
          {:ok, map()} | {:error, String.t()}
  def exchange(meta, client, code, %{verifier: verifier, nonce: nonce}) do
    form = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => client["redirect_uri"],
      "code_verifier" => verifier
    }

    {form, headers} = client_auth(client, form)

    headers = [
      {"content-type", "application/x-www-form-urlencoded"},
      {"accept", "application/json"} | headers
    ]

    with {:ok, %{"id_token" => id_token}} when is_binary(id_token) <-
           post_form(meta["token_endpoint"], headers, URI.encode_query(form)) |> token_answer(),
         {:ok, jwks} <- get_json(meta["jwks_uri"]) |> jwks_answer() do
      validate(id_token, jwks, %{issuer: client["issuer"], client_id: client["client_id"]}, nonce)
    end
  end

  defp client_auth(%{"token_auth" => "client_secret_post"} = c, form),
    do:
      {Map.merge(form, %{"client_id" => c["client_id"], "client_secret" => c["client_secret"]}),
       []}

  defp client_auth(c, form) do
    # RFC 6749 §2.3.1: both parts form-encoded before base64
    basic = Base.encode64(www(c["client_id"]) <> ":" <> www(c["client_secret"] || ""))
    {Map.put(form, "client_id", c["client_id"]), [{"authorization", "Basic " <> basic}]}
  end

  defp www(s), do: URI.encode_www_form(s)

  defp token_answer({:ok, %{"id_token" => _} = body}), do: {:ok, body}

  defp token_answer({:ok, %{"error" => e} = body}),
    do: {:error, "token endpoint: #{e} #{body["error_description"] || ""}" |> String.trim()}

  defp token_answer({:ok, _}), do: {:error, "token endpoint: no id_token in the answer"}
  defp token_answer({:error, reason}), do: {:error, "token endpoint: #{reason}"}

  defp jwks_answer({:ok, %{"keys" => keys}}) when is_list(keys), do: {:ok, keys}
  defp jwks_answer({:ok, _}), do: {:error, "jwks_uri: not a JWK set"}
  defp jwks_answer({:error, reason}), do: {:error, "jwks_uri: #{reason}"}

  @doc "Validates an ID token (see the moduledoc) against a JWK list; `{:ok, claims}` or `{:error, why}`."
  @spec validate(String.t(), [map()], %{issuer: String.t(), client_id: String.t()}, String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def validate(jwt, jwks, %{issuer: iss, client_id: aud}, nonce) when is_binary(jwt) do
    now = System.os_time(:second)

    with [h, p, s] <- String.split(jwt, "."),
         {:ok, header} <- json(h),
         {:ok, {kind, digest}} <- alg(header["alg"]),
         {:ok, key} <- key(jwks, header["kid"], kind),
         {:ok, sig} <- b64(s),
         true <- verify(h <> "." <> p, digest, sig, key) || {:error, "bad signature"},
         {:ok, claims} <- json(p),
         :ok <- claims(claims, iss, aud, nonce, now) do
      {:ok, claims}
    else
      {:error, why} when is_binary(why) -> {:error, "id_token: " <> why}
      _ -> {:error, "id_token: malformed"}
    end
  end

  def validate(_jwt, _jwks, _expect, _nonce), do: {:error, "id_token: malformed"}

  defp alg(alg) do
    case Map.fetch(@algs, alg) do
      {:ok, v} -> {:ok, v}
      :error -> {:error, "alg #{inspect(alg)} is not accepted"}
    end
  end

  defp key(jwks, kid, kind) do
    usable = Enum.filter(jwks, &(is_map(&1) and &1["use"] in [nil, "sig"] and kty(&1) == kind))

    found =
      case {kid, usable} do
        {nil, [only]} -> only
        {nil, _} -> nil
        {kid, keys} -> Enum.find(keys, &(&1["kid"] == kid))
      end

    case found && public_key(found) do
      nil -> {:error, "no signing key #{inspect(kid)} in the JWKS"}
      key -> {:ok, key}
    end
  end

  defp kty(%{"kty" => "RSA"}), do: :rsa
  defp kty(%{"kty" => "EC"}), do: :ec
  defp kty(_), do: nil

  @curves %{"P-256" => {1, 2, 840, 10_045, 3, 1, 7}, "P-384" => {1, 3, 132, 0, 34}}

  @doc false
  def public_key(%{"kty" => "RSA", "n" => n, "e" => e}) do
    with {:ok, nb} <- b64(n),
         {:ok, eb} <- b64(e),
         do: {:RSAPublicKey, :binary.decode_unsigned(nb), :binary.decode_unsigned(eb)},
         else: (_ -> nil)
  end

  def public_key(%{"kty" => "EC", "crv" => crv, "x" => x, "y" => y})
      when is_map_key(@curves, crv) do
    with {:ok, xb} <- b64(x),
         {:ok, yb} <- b64(y),
         do: {{:ECPoint, <<4, xb::binary, yb::binary>>}, {:namedCurve, @curves[crv]}},
         else: (_ -> nil)
  end

  def public_key(_jwk), do: nil

  # JWS EC signatures are r || s; :public_key wants DER
  defp verify(input, digest, sig, {{:ECPoint, _}, _} = key) do
    half = div(byte_size(sig), 2)
    <<r::binary-size(^half), s::binary-size(^half)>> = sig

    der =
      :public_key.der_encode(
        :"ECDSA-Sig-Value",
        {:"ECDSA-Sig-Value", :binary.decode_unsigned(r), :binary.decode_unsigned(s)}
      )

    :public_key.verify(input, digest, der, key)
  rescue
    _ -> false
  end

  defp verify(input, digest, sig, key), do: :public_key.verify(input, digest, sig, key)

  defp claims(c, iss, aud, nonce, now) do
    with :ok <- audience(c, iss, aud), :ok <- times(c, now), do: subject(c, nonce)
  end

  defp audience(c, iss, aud) do
    auds = List.wrap(c["aud"])

    cond do
      c["iss"] != iss -> {:error, "iss #{inspect(c["iss"])} is not the issuer"}
      aud not in auds -> {:error, "aud does not contain the client id"}
      length(auds) > 1 and c["azp"] != aud -> {:error, "azp is not the client id"}
      true -> :ok
    end
  end

  defp times(c, now) do
    cond do
      not is_integer(c["exp"]) or c["exp"] + @leeway <= now ->
        {:error, "expired"}

      not is_integer(c["iat"]) or c["iat"] - @leeway > now ->
        {:error, "iat is in the future"}

      c["iat"] + @max_age < now ->
        {:error, "issued too long ago"}

      is_integer(c["nbf"]) and c["nbf"] - @leeway > now ->
        {:error, "not valid yet (nbf)"}

      true ->
        :ok
    end
  end

  defp subject(c, nonce) do
    cond do
      not is_binary(c["nonce"]) or not Plug.Crypto.secure_compare(c["nonce"], nonce) ->
        {:error, "nonce mismatch"}

      not is_binary(c["sub"]) ->
        {:error, "no sub"}

      true ->
        :ok
    end
  end

  defp get_json(url), do: url |> request("GET", [{"accept", "application/json"}], "") |> decode()

  defp post_form(url, headers, body), do: url |> request("POST", headers, body) |> decode()

  defp request(url, method, headers, body) do
    impl().request(method, url, headers, body,
      timeout: 10_000,
      max_body: 1_048_576,
      allow_private: true
    )
  end

  # an OAuth error answer (400 with {"error": ...}) is decoded too, so the message can name it
  defp decode({:ok, %{status: s, body: b}}) when s in 200..299 or s == 400 do
    case Jason.decode(b) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> {:error, "HTTP #{s}: not a JSON object"}
    end
  end

  defp decode({:ok, %{status: s}}), do: {:error, "HTTP #{s}"}
  defp decode({:error, reason}), do: {:error, inspect(reason)}

  defp impl, do: Keyword.get(Application.get_env(:ket, Ket.Accounts.SSO, []), :http, Ket.Egress)

  defp b64(s) when is_binary(s) do
    case Base.url_decode64(s, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, "malformed"}
    end
  end

  defp b64(_), do: {:error, "malformed"}

  defp json(seg) do
    with {:ok, bin} <- b64(seg),
         {:ok, %{} = m} <- Jason.decode(bin) do
      {:ok, m}
    else
      _ -> {:error, "malformed"}
    end
  end
end
