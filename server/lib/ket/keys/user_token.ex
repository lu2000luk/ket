defmodule Ket.Keys.UserToken do
  @moduledoc """
  Ket user token verification (01 §4.7): a compact JWS, `alg` HS256, claims
  `{"sub": app_user_id, "env": "env_…", "iat", "exp", "kid"}`, signed with one of the env's identity secrets.
  The HMAC key is the secret string exactly as revealed (its ASCII bytes), so any JWT library can mint it.

  `kid` (header, else claims) picks the secret; without one every active secret is tried (at most two).
  Checks: signature (constant time), `env`, `exp` not past, `iat` and `nbf` (optional) not in the future (with a 60 s
  leeway for client clock skew), `0 < exp − iat ≤ 7 d`, `sub` a non-empty string of at most 200 bytes
  (the distinct-id limit, 02 §2.2). Tokens are never logged; a failure emits
  `[:ket, :identity, :token_invalid]` with `%{reason: atom}` (`ket_identity_token_invalid_total{reason}`).
  """

  @max_bytes 4096
  @max_ttl 7 * 86_400
  @leeway 60
  @max_sub 200

  @type reason ::
          :malformed
          | :bad_alg
          | :unknown_env
          | :unknown_kid
          | :bad_signature
          | :wrong_env
          | :expired
          | :not_yet_valid
          | :ttl_too_long
          | :bad_claims

  @doc "Verifies `token` for `env_id` with `secrets` (`[{kid, secret}]`) at `now` (unix s)."
  @spec verify(String.t(), term(), [{String.t(), String.t()}], integer()) ::
          {:ok, String.t()} | {:error, reason()}
  def verify(env_id, token, secrets, now) do
    with {:ok, h64, p64, sig} <- split(token),
         {:ok, %{"alg" => alg} = header} <- json(h64),
         :ok <- if(alg == "HS256", do: :ok, else: {:error, :bad_alg}),
         # RFC 7515 §4.1.11: no `crit` extension is understood
         :ok <- if(Map.has_key?(header, "crit"), do: {:error, :malformed}, else: :ok),
         {:ok, claims} <- json(p64),
         :ok <- signature(secrets, header["kid"] || claims["kid"], h64 <> "." <> p64, sig) do
      claims(claims, env_id, now)
    else
      {:ok, _} -> {:error, :malformed}
      {:error, _} = e -> e
    end
  end

  defp split(token) when is_binary(token) and byte_size(token) <= @max_bytes do
    with [h, p, s] <- :binary.split(token, ".", [:global]),
         {:ok, sig} when byte_size(sig) == 32 <- Base.url_decode64(s, padding: false) do
      {:ok, h, p, sig}
    else
      _ -> {:error, :malformed}
    end
  end

  defp split(_), do: {:error, :malformed}

  defp json(b64) do
    with {:ok, bin} <- Base.url_decode64(b64, padding: false),
         %{} = m <- :json.decode(bin) do
      {:ok, m}
    else
      _ -> {:error, :malformed}
    end
  catch
    _, _ -> {:error, :malformed}
  end

  defp signature(secrets, kid, input, sig) when is_binary(kid) do
    case List.keyfind(secrets, kid, 0) do
      {_, secret} -> if(mac_ok?(secret, input, sig), do: :ok, else: {:error, :bad_signature})
      nil -> {:error, :unknown_kid}
    end
  end

  defp signature(secrets, _kid, input, sig) do
    if Enum.any?(secrets, fn {_, secret} -> mac_ok?(secret, input, sig) end),
      do: :ok,
      else: {:error, :bad_signature}
  end

  defp mac_ok?(secret, input, sig),
    do: :crypto.hash_equals(:crypto.mac(:hmac, :sha256, secret, input), sig)

  # NumericDate may be a float (RFC 7519 §2; some minters emit `1.7e9`): floored
  defp claims(%{"sub" => sub, "env" => env, "iat" => iat, "exp" => exp} = c, env_id, now)
       when is_binary(sub) and is_number(iat) and is_number(exp) do
    nbf = Map.get(c, "nbf", iat)
    {iat, exp} = {floor(iat), floor(exp)}

    cond do
      sub == "" or byte_size(sub) > @max_sub or exp <= iat or not is_number(nbf) ->
        {:error, :bad_claims}

      env != env_id ->
        {:error, :wrong_env}

      true ->
        lifetime(sub, iat, exp, max(iat, floor(nbf)), now)
    end
  end

  defp claims(_, _, _), do: {:error, :bad_claims}

  defp lifetime(sub, iat, exp, nbf, now) do
    cond do
      exp - iat > @max_ttl -> {:error, :ttl_too_long}
      exp + @leeway <= now -> {:error, :expired}
      nbf - @leeway > now -> {:error, :not_yet_valid}
      true -> {:ok, sub}
    end
  end
end
