defmodule Ket.Peering.Seal do
  @moduledoc """
  The crypto of pairing by code (21 §8.3): the remote seals the new share key to the requester's X25519 public key,
  so only the instance that started the request can read it, and both sides show the same code.

  `seal/3`: an ephemeral X25519 key pair (RFC 7748), HKDF-SHA256 (RFC 5869) over the shared secret with both public
  keys and `context` in `info`, AES-256-GCM with `context` as AAD: the shape of HPKE base mode (RFC 9180), which
  OTP does not ship. An all-zero shared secret (a low-order public key) is refused, as RFC 9180 §7.1.4 demands.

  `code/4`: 60 bits of SHA-256 over the request id, the requester's public key and instance id, and a nonce of the
  remote, as `KET-XXXX-XXXX-XXXX`. The local instance computes it from its own key, so a changed key or id shows as a
  different code when the two admins compare. Who sits between the two picks an id and a nonce and may try them until
  the codes agree: 40 bits fall to one GPU in minutes, 60 bits take it years and a request lives a day.
  """
  @label "ket-peering-seal-v1"
  @code_label "ket-peering-code-v1"
  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  @doc "A new key pair: `{public, private}`, 32 bytes each."
  @spec keypair() :: {binary(), binary()}
  def keypair, do: :crypto.generate_key(:ecdh, :x25519)

  @doc "Seals `plain` to `public`: a JSON-ready map of base64 values."
  @spec seal(binary(), binary(), String.t()) :: {:ok, map()} | {:error, :bad_key}
  def seal(plain, public, context) do
    {epk, esk} = keypair()

    with {:ok, key, iv} <- derive(public, esk, epk, public, context) do
      {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plain, context, true)
      {:ok, %{"v" => 1, "epk" => Base.encode64(epk), "ct" => Base.encode64(ct <> tag)}}
    end
  end

  @doc "Opens `seal/3` with the requester's key pair and the same `context`."
  @spec open(term(), {binary(), binary()}, String.t()) :: {:ok, binary()} | {:error, :invalid}
  def open(%{"v" => 1, "epk" => epk, "ct" => ct}, {public, private}, context) do
    with {:ok, epk} when byte_size(epk) == 32 <- decode(epk),
         {:ok, sealed} when byte_size(sealed) > 16 <- decode(ct),
         {:ok, key, iv} <- derive(epk, private, epk, public, context),
         n = byte_size(sealed) - 16,
         <<body::binary-size(^n), tag::binary-16>> = sealed,
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, body, context, tag, false) do
      {:ok, plain}
    else
      _ -> {:error, :invalid}
    end
  end

  def open(_sealed, _keys, _context), do: {:error, :invalid}

  defp decode(v) when is_binary(v), do: Base.decode64(v)
  defp decode(_v), do: :error

  defp derive(theirs, ours, epk, public, context) when byte_size(theirs) == 32 do
    case shared(theirs, ours) do
      {:ok, secret} ->
        <<key::binary-32, iv::binary-12, _::binary>> =
          hkdf(secret, [@label, epk, public, context])

        {:ok, key, iv}

      :error ->
        {:error, :bad_key}
    end
  end

  defp derive(_theirs, _ours, _epk, _public, _context), do: {:error, :bad_key}

  defp shared(theirs, ours) do
    case :crypto.compute_key(:ecdh, theirs, ours, :x25519) do
      <<0::256>> -> :error
      secret -> {:ok, secret}
    end
  rescue
    # OpenSSL itself fails the derivation for a low-order point
    _ -> :error
  end

  # RFC 5869 extract (no salt) and two expand blocks
  defp hkdf(secret, info) do
    prk = hmac(<<0::256>>, secret)
    t1 = hmac(prk, [info, 1])
    t1 <> hmac(prk, [t1, info, 2])
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

  @doc "The pairing code of a request."
  @spec code(String.t(), binary(), String.t(), binary()) :: String.t()
  def code(request_id, public_key, instance_id, nonce) do
    parts =
      for p <- [@code_label, request_id, public_key, instance_id, nonce],
          do: [<<byte_size(p)::32>>, p]

    <<bits::bitstring-60, _::bitstring>> = :crypto.hash(:sha256, parts)
    shown(for <<i::5 <- bits>>, into: "", do: <<Enum.at(@alphabet, i)>>)
  end

  defp shown(chars),
    do: "KET-" <> (~r/.{1,4}/ |> Regex.scan(chars) |> Enum.map_join("-", &hd/1))

  @doc "A typed code in its shown form: upper case, dashes and spaces fixed, Crockford's I L O read as digits."
  @spec normalize_code(String.t()) :: String.t()
  def normalize_code(text) do
    chars = text |> String.upcase() |> String.replace(~r/[^0-9A-Z]/, "")
    chars = if byte_size(chars) > 12, do: String.replace_prefix(chars, "KET", ""), else: chars
    chars |> String.replace(~w(I L O), &%{"I" => "1", "L" => "1", "O" => "0"}[&1]) |> shown()
  end

  @doc "What a code or poll secret is stored as."
  @spec digest(String.t()) :: binary()
  def digest(secret), do: :crypto.hash(:sha256, secret)
end
