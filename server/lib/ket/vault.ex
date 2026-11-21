defmodule Ket.Vault do
  @moduledoc """
  Envelope encryption for secrets at rest (01 §13, OD-25): AES-256-GCM with a fresh 32-byte data key (DEK) per
  record; the DEK is wrapped by a key-encryption key (KEK) of the keyring.

  Keyring: `KET_ENCRYPTION_KEYS` (`kid:base64(32 bytes)`, comma list, parsed by `Ket.Config` into
  `config :ket, :boot, encryption_keys: [{kid, key}]`). The first entry wraps new DEKs, every listed kid unwraps.
  Without it, `config :ket, Ket.Vault, keys: [{kid, key}]` (dev and test configs set a fixed key); with neither,
  `encrypt/2` is `{:error, :no_keys}`.

  Envelope (version 1): `<<1, kid_len, kid, wrap_iv::12, wrap_tag::16, wrapped_dek::32, iv::12, tag::16, ct>>`.
  The DEK wrap is bound to the kid (AAD `"ket-dek:" <> kid`) and the payload to the caller's `aad` (e.g. the row it
  belongs to), so a ciphertext copied onto another row does not decrypt. `rewrap/1` re-wraps the DEK under the
  active key without touching the payload (keyring rotation: prepend a key, rewrap, drop the old one).

  shortcut: the KMS/Vault transit backend (`KET_KMS_URI`) and the `vault.rewrap` job are #53; `rewrap/1` is the
  primitive both use.
  """
  use Boundary, deps: [], exports: []

  @version 1

  @type kid :: String.t()

  @doc "The keyring, active key first."
  @spec keys() :: [{kid(), <<_::256>>}]
  def keys do
    Keyword.get(Application.get_env(:ket, :boot, []), :encryption_keys) ||
      Keyword.get(Application.get_env(:ket, __MODULE__, []), :keys, [])
  end

  @doc "The kid that wraps new data keys, or nil without a keyring."
  @spec active_kid() :: kid() | nil
  def active_kid do
    case keys() do
      [{kid, _} | _] -> kid
      [] -> nil
    end
  end

  @doc "Encrypts `plaintext` bound to `aad`. Returns the envelope and the kid that wrapped its data key."
  @spec encrypt(binary(), binary()) :: {:ok, binary(), kid()} | {:error, :no_keys}
  def encrypt(plaintext, aad) when is_binary(plaintext) and is_binary(aad) do
    case keys() do
      [{kid, kek} | _] ->
        dek = :crypto.strong_rand_bytes(32)
        iv = :crypto.strong_rand_bytes(12)
        {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, dek, iv, plaintext, aad, true)
        {:ok, wrap(kid, kek, dek) <> iv <> tag <> ct, kid}

      [] ->
        {:error, :no_keys}
    end
  end

  @doc "Decrypts an `encrypt/2` envelope with the same `aad`."
  @spec decrypt(binary(), binary()) ::
          {:ok, binary()} | {:error, :unknown_kid | :invalid}
  def decrypt(envelope, aad) when is_binary(envelope) and is_binary(aad) do
    with {:ok, kid, wrapped, rest} <- split(envelope),
         {:ok, dek} <- unwrap(kid, wrapped),
         <<iv::binary-12, tag::binary-16, ct::binary>> <- rest,
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, dek, iv, ct, aad, tag, false) do
      {:ok, plain}
    else
      {:error, _} = e -> e
      _ -> {:error, :invalid}
    end
  end

  @doc "The kid an envelope's data key is wrapped with."
  @spec kid(binary()) :: {:ok, kid()} | {:error, :invalid}
  def kid(envelope) do
    case split(envelope) do
      {:ok, kid, _, _} -> {:ok, kid}
      e -> e
    end
  end

  @doc "Re-wraps the envelope's data key under the active key; the payload bytes stay as they are."
  @spec rewrap(binary()) :: {:ok, binary(), kid()} | {:error, :no_keys | :unknown_kid | :invalid}
  def rewrap(envelope) do
    with {:ok, kid, wrapped, rest} <- split(envelope),
         {:ok, dek} <- unwrap(kid, wrapped) do
      case keys() do
        [{active, kek} | _] -> {:ok, wrap(active, kek, dek) <> rest, active}
        [] -> {:error, :no_keys}
      end
    end
  end

  @doc "First 8 hex chars of sha256(plaintext): tells a changed value from an unchanged one, never the value."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(plaintext),
    do: :crypto.hash(:sha256, plaintext) |> binary_part(0, 4) |> Base.encode16(case: :lower)

  @doc "Parses a keyring string (`kid:base64(32 bytes)`, comma list); used by `Ket.Config`."
  @spec parse_keyring(String.t()) :: {:ok, [{kid(), binary()}]} | :error
  def parse_keyring(raw) do
    entries =
      for item <- String.split(raw, ",", trim: true) do
        with [kid, b64] <- String.split(String.trim(item), ":", parts: 2),
             true <- Regex.match?(~r/\A[A-Za-z0-9_.-]{1,32}\z/, kid),
             {:ok, <<_::binary-32>> = key} <- Base.decode64(b64) do
          {kid, key}
        else
          _ -> :error
        end
      end

    kids = for {kid, _} <- entries, do: kid

    if entries != [] and :error not in entries and Enum.uniq(kids) == kids,
      do: {:ok, entries},
      else: :error
  end

  defp wrap(kid, kek, dek) do
    iv = :crypto.strong_rand_bytes(12)

    {wdek, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, kek, iv, dek, "ket-dek:" <> kid, true)

    <<@version, byte_size(kid), kid::binary, iv::binary, tag::binary, wdek::binary>>
  end

  defp split(<<@version, n, kid::binary-size(n), wrapped::binary-60, rest::binary>>),
    do: {:ok, kid, wrapped, rest}

  defp split(_), do: {:error, :invalid}

  defp unwrap(kid, <<iv::binary-12, tag::binary-16, wdek::binary-32>>) do
    case List.keyfind(keys(), kid, 0) do
      {_, kek} ->
        case :crypto.crypto_one_time_aead(
               :aes_256_gcm,
               kek,
               iv,
               wdek,
               "ket-dek:" <> kid,
               tag,
               false
             ) do
          dek when is_binary(dek) -> {:ok, dek}
          :error -> {:error, :invalid}
        end

      nil ->
        {:error, :unknown_kid}
    end
  end
end
