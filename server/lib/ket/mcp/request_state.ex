defmodule Ket.MCP.RequestState do
  @moduledoc """
  The sealed MRTR `requestState` of a confirmation (07 §4.7): what the server needs on the client's retry, held by
  the client and opaque to it.

      requestState = base64url_nopad(0x01 | nonce[12] | ciphertext | tag[16])
        cipher = AES-256-GCM, key = HKDF-SHA256(KET_SECRET_KEY_BASE, info = "ket.mcp.request_state.v1", 32 bytes)
        aad    = "ket.mcp.rs.v1" <> key_id          (binds it to the presenting token's key)
        plaintext = JSON {"sub", "kid", "m", "n", "d", "p", "exp"}

  `sub` = the member (or, for a service account, the key) the call acts for, `kid` the token's key, `m`/`n` the
  method and tool, `d` the base64url SHA-256 of the canonical arguments (`Ket.Ops.Proposals.digest/1`), `p` the
  proposal, `exp` unix seconds (10 minutes). `open/3` checks the tag (constant time), the version byte, `kid` and
  `exp`; the caller compares `sub`, `n` and `d` with the retried call.
  """
  @version 1
  @ttl 600
  @info "ket.mcp.request_state.v1"
  @aad "ket.mcp.rs.v1"

  @doc "Seals `claims` (string keys; `exp` is added) for the token with key id `key_id`."
  @spec seal(map(), String.t() | nil, integer()) :: String.t()
  def seal(claims, key_id, now \\ System.system_time(:second)) do
    plaintext = claims |> Map.merge(%{"kid" => key_id, "exp" => now + @ttl}) |> Jason.encode!()
    nonce = :crypto.strong_rand_bytes(12)

    {ct, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key(), nonce, plaintext, aad(key_id), true)

    Base.url_encode64(<<@version, nonce::binary, ct::binary, tag::binary>>, padding: false)
  end

  @doc "The claims of `token` when it is intact, issued to `key_id` and not expired; `:error` otherwise."
  @spec open(term(), String.t() | nil, integer()) :: {:ok, map()} | :error
  def open(token, key_id, now \\ System.system_time(:second))

  def open(token, key_id, now) when is_binary(token) and byte_size(token) <= 4096 do
    with {:ok, <<@version, nonce::binary-12, rest::binary>>} when byte_size(rest) >= 16 <-
           Base.url_decode64(token, padding: false),
         {ct, tag} = split_tag(rest),
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key(), nonce, ct, aad(key_id), tag, false),
         {:ok, %{"kid" => ^key_id, "exp" => exp} = claims} when is_integer(exp) and exp > now <-
           Jason.decode(plain) do
      {:ok, claims}
    else
      _ -> :error
    end
  end

  def open(_token, _key_id, _now), do: :error

  defp split_tag(rest),
    do: {binary_part(rest, 0, byte_size(rest) - 16), binary_part(rest, byte_size(rest), -16)}

  defp aad(key_id), do: @aad <> (key_id || "")

  # HKDF-SHA256 (RFC 5869) with an empty salt; one 32-byte block
  defp key do
    ikm = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-mcp-request-state"
    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, ikm)
    :crypto.mac(:hmac, :sha256, prk, @info <> <<1>>)
  end
end
