defmodule Ket.Revenue.JWS do
  @moduledoc """
  Compact JWS / JWT over `:public_key` (no JOSE dependency):

    * `verify_x5c/2` - an ES256 JWS whose `x5c` header chain ends in one of the trusted roots (App Store Server
      Notifications V2 and every signed field inside them). The chain is the leaf and intermediate from the header,
      validated by `:public_key.pkix_path_validation/3` against each trusted root DER (the header's own root, if any,
      is ignored), at the current time. Apple's marker extensions are required: the leaf carries
      1.2.840.113635.100.6.11.1 and the intermediate 1.2.840.113635.100.6.2.1.
    * `verify_rs256/2` - an RS256 JWT against a key set `%{kid => {:RSAPublicKey, n, e}}` (Google's OIDC JWKS).
    * `sign_rs256/2` - an RS256 JWT with a PEM private key (the Play service account's token request).

  Errors are atoms; nothing here logs.
  """
  require Record

  Record.defrecordp(
    :otp_cert,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :otp_tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  @apple_leaf {1, 2, 840, 113_635, 100, 6, 11, 1}
  @apple_intermediate {1, 2, 840, 113_635, 100, 6, 2, 1}
  @max_bytes 262_144

  @doc "Verifies an x5c-chained ES256 JWS; `{:ok, claims}` or `{:error, reason}`."
  @spec verify_x5c(term(), [binary()]) :: {:ok, map()} | {:error, atom()}
  def verify_x5c(jws, roots) when is_binary(jws) and byte_size(jws) <= @max_bytes do
    with [h, p, s] <- String.split(jws, "."),
         {:ok, %{"alg" => "ES256", "x5c" => [leaf_b64, inter_b64 | _]}}
         when is_binary(leaf_b64) and is_binary(inter_b64) <- json(h),
         {:ok, leaf} <- Base.decode64(leaf_b64),
         {:ok, inter} <- Base.decode64(inter_b64),
         {:ok, key} <- chain(roots, inter, leaf),
         :ok <- markers(inter, leaf),
         {:ok, sig} <- b64(s),
         true <- es256?(h <> "." <> p, sig, key) || {:error, :bad_signature},
         {:ok, claims} <- json(p) do
      {:ok, claims}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :malformed}
    end
  end

  def verify_x5c(_jws, _roots), do: {:error, :malformed}

  defp chain(roots, inter, leaf) do
    Enum.find_value(roots, {:error, :untrusted_chain}, fn root ->
      case :public_key.pkix_path_validation(root, [inter, leaf], []) do
        {:ok, {{_alg, point, params}, _policy}} -> {:ok, {point, params}}
        {:error, _} -> nil
      end
    end)
  catch
    _, _ -> {:error, :untrusted_chain}
  end

  defp markers(inter, leaf) do
    if has_ext?(leaf, @apple_leaf) and has_ext?(inter, @apple_intermediate),
      do: :ok,
      else: {:error, :untrusted_chain}
  end

  defp has_ext?(der, oid) do
    tbs = der |> :public_key.pkix_decode_cert(:otp) |> otp_cert(:tbsCertificate)
    exts = otp_tbs(tbs, :extensions)
    is_list(exts) and Enum.any?(exts, &(elem(&1, 1) == oid))
  end

  # JWS ES256 signatures are r || s (32 bytes each); :public_key wants DER
  defp es256?(input, <<r::256, s::256>>, {point, params}) do
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    :public_key.verify(input, :sha256, der, {point, params})
  end

  defp es256?(_input, _sig, _key), do: false

  @doc "Verifies an RS256 JWT against `keys` (`%{kid => RSA public key}`); `{:ok, claims}` or `{:error, reason}`."
  @spec verify_rs256(term(), %{String.t() => tuple()}) ::
          {:ok, map()} | {:error, atom()}
  def verify_rs256(jwt, keys) when is_binary(jwt) and byte_size(jwt) <= 16_384 do
    with [h, p, s] <- String.split(jwt, "."),
         {:ok, %{"alg" => "RS256"} = header} <- json(h),
         {:ok, key} <- Map.fetch(keys, header["kid"]) |> fetched(),
         {:ok, sig} <- b64(s),
         true <- :public_key.verify(h <> "." <> p, :sha256, sig, key) || {:error, :bad_signature},
         {:ok, claims} <- json(p) do
      {:ok, claims}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :malformed}
    end
  end

  def verify_rs256(_jwt, _keys), do: {:error, :malformed}

  defp fetched({:ok, key}), do: {:ok, key}
  defp fetched(:error), do: {:error, :unknown_key}

  @doc "The `kid` of a JWT header, or nil."
  @spec kid(term()) :: String.t() | nil
  def kid(jwt) when is_binary(jwt) do
    with [h | _] <- String.split(jwt, ".", parts: 2),
         {:ok, %{"kid" => kid}} when is_binary(kid) <- json(h),
         do: kid,
         else: (_ -> nil)
  end

  def kid(_), do: nil

  @doc "An RS256 JWT of `claims` signed with the PEM private key `pem`."
  @spec sign_rs256(map(), String.t()) :: {:ok, String.t()} | {:error, :bad_key}
  def sign_rs256(claims, pem) do
    [entry | _] = :public_key.pem_decode(pem)
    key = :public_key.pem_entry_decode(entry)
    input = enc(%{alg: "RS256", typ: "JWT"}) <> "." <> enc(claims)

    {:ok,
     input <> "." <> Base.url_encode64(:public_key.sign(input, :sha256, key), padding: false)}
  rescue
    _ -> {:error, :bad_key}
  catch
    _, _ -> {:error, :bad_key}
  end

  @doc "An RSA public key from a JWK's base64url `n` and `e`."
  @spec rsa_key(map()) :: tuple() | nil
  def rsa_key(%{"kty" => "RSA", "n" => n, "e" => e}) do
    with {:ok, nb} <- b64(n),
         {:ok, eb} <- b64(e),
         do: {:RSAPublicKey, :binary.decode_unsigned(nb), :binary.decode_unsigned(eb)},
         else: (_ -> nil)
  end

  def rsa_key(_), do: nil

  defp enc(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp b64(s) do
    case Base.url_decode64(s, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :malformed}
    end
  end

  defp json(seg) do
    with {:ok, bin} <- b64(seg),
         {:ok, %{} = m} <- Jason.decode(bin) do
      {:ok, m}
    else
      _ -> {:error, :malformed}
    end
  end
end
