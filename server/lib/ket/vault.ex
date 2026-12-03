defmodule Ket.Vault do
  @moduledoc """
  Envelope encryption for secrets at rest (01 §13, OD-25): AES-256-GCM with a fresh 32-byte data key (DEK) per
  record; the DEK is wrapped by a key-encryption key (KEK). Two KEK backends, both v1:

    * **Keyring** (default): `KET_ENCRYPTION_KEYS` (`kid:base64(32 bytes)`, comma list, parsed by `Ket.Config` into
      `config :ket, :boot, encryption_keys: [{kid, key}]`). The first entry wraps new DEKs, every listed kid
      unwraps. Without it, `config :ket, Ket.Vault, keys: [{kid, key}]` (dev and test configs set a fixed key).
    * **KMS/Vault** (option): `KET_KMS_URI` (`Ket.Vault.KMS`: AWS KMS, GCP KMS, HashiCorp Vault transit; boot key
      `kms_uri`, or `config :ket, Ket.Vault, kms_uri:`). When set it wraps every new DEK; its kids are
      `kms:<provider>[:<key version>]`. Unwrapped DEKs are cached in `Ket.Vault.Cache` for 10 min, so reads do not
      call the KMS. Keyring kids still unwrap, so an install moves from keyring to KMS with `rewrap/1` (the
      `vault.rewrap` job, `Ket.Secrets.Jobs.Rewrap`).

  With neither backend, `encrypt/2` is `{:error, :no_keys}`.

  Envelopes: version 1 (keyring) `<<1, kid_len, kid, wrap_iv::12, wrap_tag::16, wrapped_dek::32, iv::12, tag::16,
  ct>>`; version 2 (KMS, the wrapped DEK is the KMS's ciphertext of variable size) `<<2, kid_len, kid,
  wrapped_len::16, wrapped, iv::12, tag::16, ct>>`. The DEK wrap is bound to the kid (keyring: AAD
  `"ket-dek:" <> kid`) and the payload to the caller's `aad` (e.g. the row it belongs to), so a ciphertext copied
  onto another row does not decrypt. `rewrap/1` re-wraps the DEK under the active backend without touching the
  payload (rotation: prepend a key or set `KET_KMS_URI`, rewrap, then drop the old key).
  """
  use Boundary, deps: [Ket.Egress, Ket.Trace], exports: [Cache, KMS]

  alias Ket.Vault.{Cache, KMS}

  @v1 1
  @v2 2

  @type kid :: String.t()
  @type error :: :no_keys | :unknown_kid | :invalid | :kms_error

  @doc "The keyring, active key first."
  @spec keys() :: [{kid(), <<_::256>>}]
  def keys do
    Keyword.get(Application.get_env(:ket, :boot, []), :encryption_keys) ||
      Keyword.get(Application.get_env(:ket, __MODULE__, []), :keys, [])
  end

  @doc "The configured KMS (`Ket.Vault.KMS.parse/1` of `KET_KMS_URI`), or nil."
  @spec kms() :: KMS.t() | nil
  def kms do
    uri =
      Keyword.get(Application.get_env(:ket, :boot, []), :kms_uri) ||
        Keyword.get(Application.get_env(:ket, __MODULE__, []), :kms_uri)

    case uri && KMS.parse(uri) do
      {:ok, kms} -> kms
      _ -> nil
    end
  end

  @doc "The backend that wraps new data keys: `:kms`, `:keyring`, or nil without either."
  @spec backend() :: :kms | :keyring | nil
  def backend do
    cond do
      kms() -> :kms
      keys() != [] -> :keyring
      true -> nil
    end
  end

  @doc "The kid that wraps new data keys (`\"kms\"` for the KMS backend), or nil without a backend."
  @spec active_kid() :: kid() | nil
  def active_kid do
    case {kms(), keys()} do
      {%{}, _} -> "kms"
      {nil, [{kid, _} | _]} -> kid
      {nil, []} -> nil
    end
  end

  @doc "Whether a record wrapped by `kid` is wrapped by the active backend (else `rewrap/1` moves it)."
  @spec current?(kid()) :: boolean()
  def current?(kid) do
    case active_kid() do
      "kms" -> String.starts_with?(kid, "kms:")
      active -> kid == active
    end
  end

  @doc "The keyring kids whose records `rewrap/1` should move (every keyring kid but the active one)."
  @spec stale_kids() :: [kid()]
  def stale_kids, do: for({kid, _} <- keys(), not current?(kid), do: kid)

  @doc "Whether `kid` can be unwrapped with the current configuration."
  @spec known?(kid()) :: boolean()
  def known?("kms:" <> _), do: kms() != nil
  def known?(kid), do: List.keymember?(keys(), kid, 0)

  @doc "Encrypts `plaintext` bound to `aad`. Returns the envelope and the kid that wrapped its data key."
  @spec encrypt(binary(), binary()) :: {:ok, binary(), kid()} | {:error, :no_keys | :kms_error}
  def encrypt(plaintext, aad) when is_binary(plaintext) and is_binary(aad) do
    dek = :crypto.strong_rand_bytes(32)

    with {:ok, header, kid} <- wrap(dek) do
      iv = :crypto.strong_rand_bytes(12)
      {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, dek, iv, plaintext, aad, true)
      {:ok, header <> iv <> tag <> ct, kid}
    end
  end

  @doc "Decrypts an `encrypt/2` envelope with the same `aad`."
  @spec decrypt(binary(), binary()) ::
          {:ok, binary()} | {:error, :unknown_kid | :invalid | :kms_error}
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

  @doc "Re-wraps the envelope's data key under the active backend; the payload bytes stay as they are."
  @spec rewrap(binary()) :: {:ok, binary(), kid()} | {:error, error()}
  def rewrap(envelope) do
    with {:ok, kid, wrapped, rest} <- split(envelope),
         {:ok, dek} <- unwrap(kid, wrapped),
         {:ok, header, new_kid} <- wrap(dek),
         do: {:ok, header <> rest, new_kid}
  end

  @doc "First 8 hex chars of sha256(plaintext): tells a changed value from an unchanged one, never the value."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(plaintext),
    do: :crypto.hash(:sha256, plaintext) |> binary_part(0, 4) |> Base.encode16(case: :lower)

  @doc """
  The configuration as an operator sees it (never key bytes): backend, active kid, keyring kids, the KMS provider
  and key.
  """
  @spec status() :: map()
  def status do
    kms = kms()

    %{
      backend: backend(),
      active_kid: active_kid(),
      keyring: for({kid, _} <- keys(), do: kid),
      kms: kms && %{provider: kms.provider, key: kms.key}
    }
  end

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

  # --- wrapping ------------------------------------------------------------------------------------------------

  # the envelope header for `dek` under the active backend
  defp wrap(dek) do
    case {kms(), keys()} do
      {%{} = kms, _} ->
        with {:ok, kid, wrapped} <- KMS.wrap(kms, dek) do
          Cache.put(wrapped, dek)

          {:ok, <<@v2, byte_size(kid), kid::binary, byte_size(wrapped)::16, wrapped::binary>>,
           kid}
        end

      {nil, [{kid, kek} | _]} ->
        iv = :crypto.strong_rand_bytes(12)

        {wdek, tag} =
          :crypto.crypto_one_time_aead(:aes_256_gcm, kek, iv, dek, "ket-dek:" <> kid, true)

        {:ok, <<@v1, byte_size(kid), kid::binary, iv::binary, tag::binary, wdek::binary>>, kid}

      {nil, []} ->
        {:error, :no_keys}
    end
  end

  defp split(<<@v1, n, kid::binary-size(n), wrapped::binary-60, rest::binary>>),
    do: {:ok, kid, wrapped, rest}

  defp split(<<@v2, n, kid::binary-size(n), w::16, wrapped::binary-size(w), rest::binary>>),
    do: {:ok, kid, wrapped, rest}

  defp split(_), do: {:error, :invalid}

  defp unwrap("kms:" <> _, wrapped) do
    case {kms(), Cache.fetch(wrapped)} do
      {nil, _} ->
        {:error, :unknown_kid}

      {_, {:ok, dek}} ->
        # 13 §15.1: a DEK from the cache marks the span unwrapping it (`ai.credentials`) `ket.cached`
        Ket.Trace.cache_hit("vault")
        {:ok, dek}

      {kms, :miss} ->
        kms |> KMS.unwrap(wrapped) |> cache_dek(wrapped)
    end
  end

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

  defp unwrap(_kid, _wrapped), do: {:error, :invalid}

  defp cache_dek({:ok, <<_::binary-32>> = dek}, wrapped) do
    Cache.put(wrapped, dek)
    {:ok, dek}
  end

  defp cache_dek({:ok, _}, _wrapped), do: {:error, :invalid}
  defp cache_dek(error, _wrapped), do: error
end
