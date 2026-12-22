defmodule Ket.Storage.Encrypted do
  @moduledoc """
  Object encryption at rest (06 §5.8): `Ket.Storage` seals objects of the personal-data kinds (`kinds/0`: by
  default `crash-dumps`, `attachments`, `feedback-media`, `replay`, `exports`, `ai-bodies`; `config :ket,
  Ket.Storage, encrypt_kinds:` overrides) with their environment's data key (`Ket.Storage.DataKeys`), whatever the
  backend. Format, byte level:

      0      4  magic "KENC"
      4      1  version = 1
      5      1  kid_len (n)
      6      n  kid (UTF-8, "<env_id>:<n>")
      6+n    7  nonce_prefix (random)
      13+n   4  chunk_size (u32 BE, 65536)
      17+n   …  chunks: AES-256-GCM ciphertext (chunk_size, the last one shorter or equal) || tag(16)
                nonce(12) = nonce_prefix || counter(u32 BE) || last_flag (0x00 | 0x01); AAD = the header bytes;
                AES key = HMAC-SHA256(data key, "KENC1 object key" || nonce_prefix), one per object, so two
                objects whose random prefixes collide still never share a (key, nonce) pair

  The STREAM construction: dropping, reordering or truncating chunks fails the tag check, and sealing and opening
  run chunk by chunk, so a 100 MiB dump is never fully in memory (`seal/4` and `open_stream/2` work on streams).
  A read recognises a sealed object by its header naming a key of the object key's own environment, so objects
  written in the clear before encryption was enabled (or with it disabled for a kind) stay readable.

  Without a vault backend (no `KET_ENCRYPTION_KEYS`, no `KET_KMS_URI`) objects are stored in the clear and a
  warning is logged once.
  """
  require Logger

  alias Ket.Storage.DataKeys

  @magic "KENC"
  @version 1
  @chunk 65_536
  @tag 16
  @kinds ~w(crash-dumps attachments feedback-media replay exports ai-bodies audience-lists dsr-files)

  @doc "The object kinds sealed by default (the `Ket.Storage.key/5` kind segment)."
  @spec kinds() :: [String.t()]
  def kinds, do: Application.get_env(:ket, Ket.Storage, [])[:encrypt_kinds] || @kinds

  @doc "The environment whose key seals a new object at `key` (an encrypted kind under a real `env_` id), or nil."
  @spec env_for(String.t()) :: String.t() | nil
  def env_for(key) do
    with [_org, _prj, env, kind | _] <- String.split(key, "/"),
         true <- kind in kinds(),
         {:ok, _} <- Ket.ID.decode(env, "env"),
         true <- backend?() do
      env
    else
      _ -> nil
    end
  end

  defp backend? do
    case Ket.Vault.backend() do
      nil -> warn_once()
      _ -> true
    end
  end

  defp warn_once do
    unless :persistent_term.get({__MODULE__, :warned}, false) do
      :persistent_term.put({__MODULE__, :warned}, true)

      Logger.warning(
        "object storage: no KET_ENCRYPTION_KEYS or KET_KMS_URI, personal-data objects are stored unencrypted"
      )
    end

    false
  end

  @doc """
  Seals `data` (iodata or an enumerable of iodata) under `env_id`'s active key and hands the sealed stream to
  `write` (a backend put). Returns the plaintext bytes written.
  """
  @spec put(String.t(), iodata() | Enumerable.t(), (Enumerable.t() ->
                                                      {:ok, term()} | {:error, term()})) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def put(env_id, data, write) do
    with {:ok, kid, key} <- DataKeys.active(env_id) do
      bytes = :counters.new(1, [])

      plain =
        data
        |> pieces()
        |> Stream.each(&:counters.add(bytes, 1, IO.iodata_length(&1)))

      with {:ok, _} <- write.(seal(plain, kid, key)), do: {:ok, :counters.get(bytes, 1)}
    end
  end

  defp pieces(data) when is_binary(data) or is_list(data), do: [data]
  defp pieces(stream), do: stream

  @doc "The sealed stream of `plain` (an enumerable of iodata): the header, then one sealed chunk at a time."
  @spec seal(Enumerable.t(), String.t(), <<_::256>>, pos_integer()) :: Enumerable.t()
  def seal(plain, kid, key, size \\ @chunk) when byte_size(kid) < 256 and size > 0 do
    prefix = :crypto.strong_rand_bytes(7)
    header = <<@magic, @version, byte_size(kid), kid::binary, prefix::binary, size::32>>
    ctx = %{key: subkey(key, prefix), prefix: prefix, header: header, size: size}

    body =
      Stream.transform(
        plain,
        fn -> {"", 0} end,
        fn piece, {buf, i} -> full_chunks(ctx, buf <> IO.iodata_to_binary(piece), i, []) end,
        fn {buf, i} -> {[seal_chunk(ctx, buf, i, 1)], {"", i + 1}} end,
        fn _ -> :ok end
      )

    Stream.concat([header], body)
  end

  # emits every chunk that is surely not the last (more bytes follow it in the buffer)
  defp full_chunks(%{size: size} = ctx, buf, i, acc) when byte_size(buf) > size do
    <<chunk::binary-size(^size), rest::binary>> = buf
    full_chunks(ctx, rest, i + 1, [seal_chunk(ctx, chunk, i, 0) | acc])
  end

  defp full_chunks(_ctx, buf, i, acc), do: {Enum.reverse(acc), {buf, i}}

  defp seal_chunk(ctx, plain, i, last) do
    {ct, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        ctx.key,
        nonce(ctx, i, last),
        plain,
        ctx.header,
        true
      )

    ct <> tag
  end

  defp nonce(ctx, i, last), do: <<ctx.prefix::binary, i::32, last>>

  defp subkey(key, prefix), do: :crypto.mac(:hmac, :sha256, key, "KENC1 object key" <> prefix)

  @doc "The kid of a sealed object of `env_id` (its first bytes suffice), or nil when `bin` is not one."
  @spec sealed_kid(binary(), String.t() | nil) :: String.t() | nil
  def sealed_kid(
        <<@magic, @version, n, kid::binary-size(n), _::binary-7, size::32, _::binary>>,
        env
      )
      when is_binary(env) and size > 0 do
    if String.starts_with?(kid, env <> ":"), do: kid
  end

  def sealed_kid(_bin, _env), do: nil

  @doc "The environment segment of an object key, or nil."
  @spec key_env(String.t()) :: String.t() | nil
  def key_env(key) do
    case String.split(key, "/") do
      [_org, _prj, "env_" <> _ = env | _] -> env
      _ -> nil
    end
  end

  @doc "`bin` as stored at `key`: opened when it is sealed for the key's environment, else as is."
  @spec maybe_open(String.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def maybe_open(key, bin) do
    env = key_env(key)
    if sealed_kid(bin, env), do: open(bin, &DataKeys.fetch(env, &1)), else: {:ok, bin}
  end

  @doc "Opens a whole sealed object; `key_fun.(kid)` returns `{:ok, key}`. Errors: `:invalid`, the key's error."
  @spec open(binary(), (String.t() -> {:ok, binary()} | {:error, term()})) ::
          {:ok, binary()} | {:error, term()}
  def open(
        <<@magic, @version, n, kid::binary-size(n), prefix::binary-7, size::32, rest::binary>> =
          bin,
        key_fun
      )
      when size > 0 do
    with {:ok, key} <- key_fun.(kid) do
      ctx = %{
        key: subkey(key, prefix),
        prefix: prefix,
        header: binary_part(bin, 0, 17 + n),
        size: size
      }

      open_all(ctx, rest, 0, [])
    end
  end

  def open(_bin, _key_fun), do: {:error, :invalid}

  defp open_all(%{size: size} = ctx, rest, i, acc) when byte_size(rest) > size + @tag do
    seg_len = size + @tag
    <<seg::binary-size(^seg_len), tail::binary>> = rest

    case open_chunk(ctx, seg, i, 0) do
      {:ok, plain} -> open_all(ctx, tail, i + 1, [plain | acc])
      error -> error
    end
  end

  defp open_all(ctx, rest, i, acc) do
    with {:ok, plain} <- open_chunk(ctx, rest, i, 1),
         do: {:ok, IO.iodata_to_binary(Enum.reverse([plain | acc]))}
  end

  defp open_chunk(ctx, seg, i, last) when byte_size(seg) >= @tag do
    ct_len = byte_size(seg) - @tag
    <<ct::binary-size(^ct_len), tag::binary-16>> = seg

    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           ctx.key,
           nonce(ctx, i, last),
           ct,
           ctx.header,
           tag,
           false
         ) do
      plain when is_binary(plain) -> {:ok, plain}
      _ -> {:error, :invalid}
    end
  end

  defp open_chunk(_ctx, _seg, _i, _last), do: {:error, :invalid}

  @doc """
  Opens a sealed object streamed as binaries (e.g. `File.stream!/2`), chunk by chunk. A bad header, an unknown key
  or a failed tag raises `ArgumentError` while the stream is consumed.
  """
  @spec open_stream(Enumerable.t(), (String.t() -> {:ok, binary()} | {:error, term()})) ::
          Enumerable.t()
  def open_stream(sealed, key_fun) do
    Stream.transform(
      sealed,
      fn -> {:header, ""} end,
      fn piece, st -> stream_step(st, piece, key_fun) end,
      &stream_last/1,
      fn _ -> :ok end
    )
  end

  defp stream_step({:header, buf}, piece, key_fun) do
    case buf <> piece do
      <<@magic, @version, n, kid::binary-size(n), prefix::binary-7, size::32, rest::binary>> = all
      when size > 0 ->
        case key_fun.(kid) do
          {:ok, key} ->
            ctx = %{
              key: subkey(key, prefix),
              prefix: prefix,
              header: binary_part(all, 0, 17 + n),
              size: size
            }

            stream_chunks(ctx, rest, 0, [])

          {:error, reason} ->
            raise ArgumentError, "sealed object: key #{inspect(reason)}"
        end

      all when byte_size(all) < 6 + 255 + 11 ->
        {[], {:header, all}}

      _ ->
        raise ArgumentError, "sealed object: bad header"
    end
  end

  defp stream_step({:body, ctx, buf, i}, piece, _key_fun),
    do: stream_chunks(ctx, buf <> piece, i, [])

  defp stream_chunks(%{size: size} = ctx, buf, i, acc) when byte_size(buf) > size + @tag do
    seg_len = size + @tag
    <<seg::binary-size(^seg_len), rest::binary>> = buf
    stream_chunks(ctx, rest, i + 1, [chunk!(ctx, seg, i, 0) | acc])
  end

  defp stream_chunks(ctx, buf, i, acc), do: {Enum.reverse(acc), {:body, ctx, buf, i}}

  defp stream_last({:body, ctx, buf, i}), do: {[chunk!(ctx, buf, i, 1)], :done}
  defp stream_last(_), do: raise(ArgumentError, "sealed object: truncated")

  defp chunk!(ctx, seg, i, last) do
    case open_chunk(ctx, seg, i, last) do
      {:ok, plain} -> plain
      _ -> raise ArgumentError, "sealed object: chunk #{i} failed authentication"
    end
  end
end
