defmodule Ket.Backups.Crypto do
  @moduledoc """
  Keys and the body cipher of `.ketbak` files (13 §5.7, §5.8).

    * A random 32-byte data key (DEK) per backup; content key = HKDF-SHA256(DEK, `"ket-backup v1 content"`), header
      MAC key = HKDF-SHA256(DEK, `"ket-backup v1 header"`).
    * Recipients wrap the DEK: `keyring` through `Ket.Vault.encrypt/2` (AAD `"ket-backup-dek:" <> backupId`, so the
      active keyring key or the KMS wraps it); `passphrase` through Argon2id (m KiB, t, p, 16-byte salt) and
      AES-256-GCM, `wrappedKey` = IV(12) ‖ ciphertext(32) ‖ tag(16), same AAD.
    * The body cipher is the STREAM construction of `Ket.Storage.Encrypted`: plaintext chunks of `chunkSize`, nonce
      = 7-byte prefix ‖ counter u32 BE ‖ last flag, a 16-byte tag per chunk, AAD = `"KBK1"` ‖ backup id (16 bytes)
      ‖ prefix. `seal/2` and `open/3` work incrementally, so no more than one chunk is buffered.
  """

  @tag 16
  # Argon2id limits a reader accepts (13 §5.7): a crafted header cannot make a restore allocate unbounded memory
  @max_m 2_097_152
  @max_t 10
  @max_p 64
  @kdf_default %{"m" => 65_536, "t" => 3, "p" => 4}

  @doc "A fresh data key."
  @spec dek() :: <<_::256>>
  def dek, do: :crypto.strong_rand_bytes(32)

  @doc "HKDF-SHA256 (RFC 5869, empty salt), one 32-byte block."
  @spec hkdf(binary(), binary()) :: <<_::256>>
  def hkdf(ikm, info) do
    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, ikm)
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)
  end

  @doc "The body (content) key of `dek`."
  @spec content_key(binary()) :: <<_::256>>
  def content_key(dek), do: hkdf(dek, "ket-backup v1 content")

  @doc "The header MAC key derived from `secret` (the DEK, or a keyring key for `auth: keyring:<kid>`)."
  @spec mac_key(binary()) :: <<_::256>>
  def mac_key(secret), do: hkdf(secret, "ket-backup v1 header")

  @doc "The default Argon2id parameters (RFC 9106 second recommended setting)."
  @spec kdf_default() :: map()
  def kdf_default, do: @kdf_default

  # --- recipients ----------------------------------------------------------------------------------------------

  @doc "Wraps `dek` for one recipient spec (`:keyring` or `{:passphrase, pw}`); `kdf` overrides the Argon2 params."
  @spec wrap(:keyring | {:passphrase, String.t()}, binary(), String.t(), map()) ::
          {:ok, map()} | {:error, atom()}
  def wrap(:keyring, dek, backup_id, _kdf) do
    with {:ok, env, kid} <- Ket.Vault.encrypt(dek, aad(backup_id)) do
      {:ok, %{"type" => "keyring", "kid" => kid, "wrappedKey" => b64(env)}}
    end
  end

  def wrap({:passphrase, pw}, dek, backup_id, kdf) when is_binary(pw) and pw != "" do
    params = Map.merge(@kdf_default, kdf || %{})
    salt = :crypto.strong_rand_bytes(16)

    with :ok <- check_kdf(params) do
      kek = argon2(pw, salt, params)
      iv = :crypto.strong_rand_bytes(12)
      {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, kek, iv, dek, aad(backup_id), true)

      {:ok,
       %{
         "type" => "passphrase",
         "kdf" => Map.merge(params, %{"alg" => "argon2id", "salt" => b64(salt)}),
         "wrappedKey" => b64(iv <> ct <> tag)
       }}
    end
  end

  def wrap(_spec, _dek, _backup_id, _kdf), do: {:error, :invalid_recipient}

  @doc """
  Unwraps the DEK through the first recipient that opens: keyring recipients whose kid this instance knows, then
  passphrase recipients when `passphrase` is given. Errors: `{:kdf_limits, params}` (refused before any key
  derivation), `:no_recipient` (nothing could be tried), `:wrong_key`.
  """
  @spec unwrap([map()], String.t(), String.t() | nil) :: {:ok, binary()} | {:error, term()}
  def unwrap(recipients, backup_id, passphrase) do
    {keyring, phrase} = Enum.split_with(recipients, &(&1["type"] == "keyring"))
    tried = for r <- keyring, Ket.Vault.known?(r["kid"] || ""), do: r
    tried = if is_binary(passphrase), do: tried ++ phrase, else: tried

    if tried == [],
      do: {:error, :no_recipient},
      else:
        Enum.reduce_while(tried, {:error, :wrong_key}, &try_one(&1, &2, backup_id, passphrase))
  end

  defp try_one(r, acc, backup_id, passphrase) do
    case unwrap_one(r, backup_id, passphrase) do
      {:ok, dek} -> {:halt, {:ok, dek}}
      {:error, {:kdf_limits, _}} = e -> {:halt, e}
      _ -> {:cont, acc}
    end
  end

  defp unwrap_one(%{"type" => "keyring", "wrappedKey" => w}, backup_id, _pw) do
    with {:ok, env} <- unb64(w),
         {:ok, <<_::binary-32>> = dek} <- Ket.Vault.decrypt(env, aad(backup_id)) do
      {:ok, dek}
    else
      _ -> {:error, :wrong_key}
    end
  end

  defp unwrap_one(%{"type" => "passphrase", "kdf" => kdf, "wrappedKey" => w}, backup_id, pw)
       when is_map(kdf) do
    with :ok <- check_kdf(kdf),
         {:ok, salt} when byte_size(salt) in 8..64 <- unb64(kdf["salt"]),
         {:ok, <<iv::binary-12, ct::binary-32, tag::binary-16>>} <- unb64(w) do
      kek = argon2(pw, salt, kdf)

      case :crypto.crypto_one_time_aead(:aes_256_gcm, kek, iv, ct, aad(backup_id), tag, false) do
        <<_::binary-32>> = dek -> {:ok, dek}
        _ -> {:error, :wrong_key}
      end
    else
      {:error, {:kdf_limits, _}} = e -> e
      _ -> {:error, :wrong_key}
    end
  end

  defp unwrap_one(_r, _backup_id, _pw), do: {:error, :wrong_key}

  @doc "Whether Argon2id params are inside the reader's limits (m a power of two KiB ≤ 2 GiB, t ≤ 10, p ≤ 64)."
  @spec check_kdf(map()) :: :ok | {:error, {:kdf_limits, map()}}
  def check_kdf(%{"m" => m, "t" => t, "p" => p} = kdf)
      when is_integer(m) and is_integer(t) and is_integer(p) do
    if kdf["alg"] in [nil, "argon2id"] and p in 1..@max_p and t in 1..@max_t and m >= 8 * p and
         m <= @max_m and Bitwise.band(m, m - 1) == 0,
       do: :ok,
       else: {:error, {:kdf_limits, Map.take(kdf, ["m", "t", "p"])}}
  end

  def check_kdf(kdf), do: {:error, {:kdf_limits, kdf}}

  # argon2_elixir takes m as log2(KiB); check_kdf/1 ensures a power of two
  defp argon2(pw, salt, %{"m" => m, "t" => t, "p" => p}) do
    pw
    |> Argon2.Base.hash_password(salt,
      t_cost: t,
      m_cost: trunc(:math.log2(m)),
      parallelism: p,
      hashlen: 32,
      argon2_type: 2,
      format: :raw_hash
    )
    |> Base.decode16!(case: :lower)
  end

  defp aad(backup_id), do: "ket-backup-dek:" <> backup_id

  @doc "`\"b64:\" <> base64`."
  @spec b64(binary()) :: String.t()
  def b64(bin), do: "b64:" <> Base.encode64(bin)

  @doc "Decodes a `b64:` string."
  @spec unb64(term()) :: {:ok, binary()} | :error
  def unb64("b64:" <> s), do: Base.decode64(s)
  def unb64(_), do: :error

  # --- the STREAM body cipher ------------------------------------------------------------------------------------

  @doc "A sealing state for `key` (the content key), the 16 raw bytes of the backup id and a random nonce prefix."
  @spec sealer(binary(), <<_::128>>, <<_::56>>, pos_integer()) :: map()
  def sealer(key, id_bytes, prefix, size) do
    %{key: key, aad: "KBK1" <> id_bytes <> prefix, prefix: prefix, size: size, buf: "", i: 0}
  end

  @doc "Feeds plaintext; returns the state and the chunks sealed so far (never the possibly-last one)."
  @spec seal(map(), iodata()) :: {map(), [binary()]}
  def seal(st, data) do
    full(st, st.buf <> IO.iodata_to_binary(data), [])
  end

  defp full(%{size: size} = st, buf, acc) when byte_size(buf) > size do
    <<chunk::binary-size(^size), rest::binary>> = buf
    full(%{st | i: st.i + 1}, rest, [seal_chunk(st, chunk, 0) | acc])
  end

  defp full(st, buf, acc), do: {%{st | buf: buf}, Enum.reverse(acc)}

  @doc "Seals the last chunk (possibly empty)."
  @spec seal_final(map()) :: binary()
  def seal_final(st), do: seal_chunk(st, st.buf, 1)

  defp seal_chunk(st, plain, last) do
    {ct, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, st.key, nonce(st, last), plain, st.aad, true)

    ct <> tag
  end

  defp nonce(st, last), do: <<st.prefix::binary, st.i::32, last>>

  @doc "An opening state (same arguments as `sealer/4`)."
  @spec opener(binary(), <<_::128>>, <<_::56>>, pos_integer()) :: map()
  def opener(key, id_bytes, prefix, size), do: sealer(key, id_bytes, prefix, size)

  @doc """
  Feeds ciphertext; calls `emit.(plain, acc)` for every chunk that is surely not the last. A failed tag raises
  `{:chunk, i}` as a throw.
  """
  @spec open(map(), binary(), term(), (binary(), term() -> term())) :: {map(), term()}
  def open(st, data, acc, emit), do: open_full(st, st.buf <> data, acc, emit)

  defp open_full(%{size: size} = st, buf, acc, emit) when byte_size(buf) > size + @tag do
    seg = size + @tag
    <<chunk::binary-size(^seg), rest::binary>> = buf
    plain = open_chunk!(st, chunk, 0)
    open_full(%{st | i: st.i + 1, buf: ""}, rest, emit.(plain, acc), emit)
  end

  defp open_full(st, buf, acc, _emit), do: {%{st | buf: buf}, acc}

  @doc "Opens the remaining (last) chunk; throws `{:chunk, i}` when it fails or is missing."
  @spec open_final(map()) :: binary()
  def open_final(st), do: open_chunk!(st, st.buf, 1)

  defp open_chunk!(st, seg, last) when byte_size(seg) >= @tag do
    n = byte_size(seg) - @tag
    <<ct::binary-size(^n), tag::binary-16>> = seg

    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           st.key,
           nonce(st, last),
           ct,
           st.aad,
           tag,
           false
         ) do
      plain when is_binary(plain) -> plain
      _ -> throw({:chunk, st.i})
    end
  end

  defp open_chunk!(st, _seg, _last), do: throw({:chunk, st.i})
end
