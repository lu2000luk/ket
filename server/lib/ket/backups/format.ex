defmodule Ket.Backups.Format do
  @moduledoc """
  The `.ketbak` container, format version 1 (13 §5; byte-level spec in `docs/reference/backup-format.md`).

      offset  size  field
      0       8     magic          89 4B 42 4B 0D 0A 1A 0A
      8       2     format_version u16 BE (1)
      10      2     flags          u16 BE (0; an unknown bit is refused)
      12      4     region_size    u32 BE (65 536): the body starts here
      16      4     header_len     u32 BE, ≤ region_size − 52
      20      32    header_mac     HMAC-SHA256(key, bytes 0..19 ‖ header JSON); see `auth`
      52      n     header JSON    canonical (sorted keys, no whitespace)
      52+n    …     zero padding up to region_size
      region  …     body: frames (`Ket.Backups.Frames`) → compression → encryption

  `auth` in the header says what `header_mac` is: `dek` (encrypted: the DEK's header key), `keyring:<kid>`
  (unencrypted on an instance with a keyring: HKDF of that keyring key) or `none` (an unkeyed SHA-256 of the same
  bytes: it catches corruption, not tampering).

  Reading decides on the version from the first 10 bytes before anything else is parsed (13 §5.3): 0, reserved
  versions (`0x8000..0xFFFF`, unless `allow_dev_format: true`) and unknown flags are `backup_format_unknown`, a
  higher version is `backup_format_too_new`, an unknown `critical` field is `backup_critical_unknown`. Wrong keys
  are `backup_key_failed`; any changed byte (header, padding, body, chunk order) is `backup_hash_mismatch` (or a
  refusal of the fields it hit).

  Writing (`write/3`) streams: the producer feeds the raw hash and each entry hash, the compressor and the STREAM
  cipher run on the same pass, the sink feeds the processed hash, and the header region (reserved first) is
  written last with `:file.pwrite/3`, into `<path>.partial` that is renamed when complete (13 §5.10). Reading
  (`reduce/4`) is a single pass too; neither keeps more than a chunk and a frame in memory.
  """

  alias Ket.Backups.{Codec, Crypto, Frames}

  @magic <<0x89, "KBK", "\r\n", 0x1A, "\n">>
  @version 1
  @region 65_536
  @prefix 52
  @read 1_048_576
  @chunk 1_048_576
  @max_chunk 16 * 1_048_576
  # `critical` names this reader understands (13 §5.3); none in version 1
  @known_critical []
  @required ~w(formatVersion processedHash rawHash compression encrypted critical backupId ketVersion createdAt
               auth scope schema rawSize processedSize manifestHash)

  @type source :: Path.t() | {:binary, binary()}

  @doc "The newest format version this Ket reads and writes."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The 8 magic bytes."
  @spec magic() :: binary()
  def magic, do: @magic

  @doc "The size of the plaintext header region (where the body starts)."
  @spec region_size() :: pos_integer()
  def region_size, do: @region

  # --- writing ---------------------------------------------------------------------------------------------------

  @doc """
  Writes a backup to `path` from `entries` (an enumerable of `%{begin: map, data: Enumerable.t(), end_meta: map}`,
  see `Ket.Backups.Frames.encode_entry/3`). Returns the header.

  Options: `:backup_id` (a `bkp_` id, default a new one), `:compression` (`{:zstd, 1..19}` default level 3,
  `{:gzip, 1..9}`, `:none`), `:recipients` (`[]` for an unencrypted file, `[:keyring]`, `[{:passphrase, pw}]` or
  both; default `[:keyring]` when a vault backend exists), `:kdf` (Argon2id `%{"m" => KiB, "t", "p"}` for the
  passphrase recipient), `:chunk_size` (plaintext bytes per GCM chunk, default 1 MiB), `:header` (more header
  fields: `scope`, `schema`, `contents`, `cutAt`, `consistency`), `:manifest` (more manifest fields; both may be
  0-arity functions, called once the body is written), `:critical`,
  `:keyring_auth` (`false`: an unencrypted file gets `auth: none` even with a keyring).
  """
  @spec write(Path.t(), Enumerable.t(), keyword) :: {:ok, map()} | {:error, Ket.Error.t()}
  def write(path, entries, opts \\ []) do
    started = DateTime.utc_now()
    id = opts[:backup_id] || Ket.ID.generate("bkp")

    with {:ok, comp} <- write_compression(opts),
         :ok <- write_chunk_size(opts),
         {:ok, id_bytes} <- id_bytes(id),
         {:ok, enc} <- write_encryption(opts, id, id_bytes) do
      partial = path <> ".partial"
      ctx = %{id: id, comp: comp, enc: enc, started: started, opts: opts}

      case :file.open(partial, [:raw, :binary, :write, :read]) do
        {:ok, fd} -> write_file(fd, partial, path, entries, ctx)
        {:error, reason} -> {:error, io_error(partial, reason)}
      end
    end
  end

  # `partial` is the caller's own backup path (staging or the CLI's --to file) plus ".partial"
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(fd, partial, path, entries, ctx) do
    header = write_body(fd, entries, ctx)
    :ok = :file.datasync(fd)
    :ok = :file.close(fd)

    case :file.rename(partial, path) do
      :ok -> {:ok, header}
      {:error, reason} -> {:error, io_error(path, reason)}
    end
  catch
    kind, reason ->
      :file.close(fd)
      File.rm(partial)

      case {kind, reason} do
        {:throw, {:io, reason}} -> {:error, io_error(partial, reason)}
        {:throw, {:ketbak, e}} -> {:error, e}
        _ -> :erlang.raise(kind, reason, __STACKTRACE__)
      end
  end

  defp write_chunk_size(opts) do
    if Keyword.get(opts, :chunk_size, @chunk) in 1..@max_chunk,
      do: :ok,
      else: {:error, Ket.Error.new(:invalid_input, "chunk_size: 1 to #{@max_chunk} bytes")}
  end

  defp write_compression(opts) do
    case Codec.normalize(Keyword.get(opts, :compression, {:zstd, 3})) do
      {:ok, comp} ->
        {:ok, comp}

      :error ->
        {:error, Ket.Error.new(:invalid_input, "compression: zstd 1-19, gzip 1-9 or none")}
    end
  end

  defp id_bytes(id) do
    case Ket.ID.decode(id, "bkp") do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, Ket.Error.new(:invalid_id, "backup_id must be a bkp_ id")}
    end
  end

  defp write_encryption(opts, id, id_bytes) do
    default = if Ket.Vault.backend(), do: [:keyring], else: []

    case Keyword.get(opts, :recipients, default) do
      [] ->
        {:ok, nil}

      specs ->
        dek = Crypto.dek()
        size = Keyword.get(opts, :chunk_size, @chunk)
        prefix = :crypto.strong_rand_bytes(7)
        wrapped = Enum.map(specs, &Crypto.wrap(&1, dek, id, opts[:kdf]))

        case Enum.find(wrapped, &match?({:error, _}, &1)) do
          nil ->
            {:ok,
             %{
               dek: dek,
               sealer: Crypto.sealer(Crypto.content_key(dek), id_bytes, prefix, size),
               meta: %{
                 "cipher" => "aes-256-gcm-stream",
                 "chunkSize" => size,
                 "noncePrefix" => Crypto.b64(prefix),
                 "recipients" => Enum.map(wrapped, &elem(&1, 1))
               }
             }}

          {:error, reason} ->
            {:error, wrap_error(reason)}
        end
    end
  end

  defp wrap_error(:no_keys),
    do:
      Ket.Error.new(
        :backup_key_failed,
        "a keyring recipient needs KET_ENCRYPTION_KEYS or KET_KMS_URI"
      )

  defp wrap_error({:kdf_limits, _}),
    do:
      Ket.Error.new(
        :invalid_input,
        "kdf: Argon2id m must be a power of two KiB ≤ 2 GiB, t ≤ 10, p ≤ 64"
      )

  defp wrap_error(reason),
    do: Ket.Error.new(:backup_key_failed, "cannot wrap the data key: #{inspect(reason)}")

  defp write_body(fd, entries, ctx) do
    :ok = io(:file.write(fd, <<0::size(@region * 8)>>))

    w = %{
      fd: fd,
      raw: :crypto.hash_init(:sha256),
      raw_size: 0,
      proc: :crypto.hash_init(:sha256),
      proc_size: 0,
      comp: Codec.compressor(ctx.comp),
      sealer: ctx.enc && ctx.enc.sealer
    }

    {w, summaries} =
      Enum.reduce(entries, {w, []}, fn entry, {w, acc} ->
        {w, summary} = Frames.encode_entry(entry, w, &push_frame/2)
        {w, [summary | acc]}
      end)

    manifest =
      ctx.opts
      |> Keyword.get(:manifest, %{})
      |> lazy()
      |> stringify()
      |> Map.put("entries", Enum.reverse(summaries))

    {mframe, mhash} = Frames.manifest_frame(manifest)
    w = w |> push(mframe) |> push(Frames.end_frame())
    w = w |> processed(Codec.finish(w.comp)) |> seal_last()
    header = header(w, mhash, ctx)
    :ok = io(:file.pwrite(fd, 0, region(header, ctx)))
    header
  end

  defp push_frame(data, w), do: push(w, data)

  defp push(w, data) do
    w = %{
      w
      | raw: :crypto.hash_update(w.raw, data),
        raw_size: w.raw_size + IO.iodata_length(data)
    }

    processed(w, Codec.compress(w.comp, data))
  end

  defp processed(%{sealer: nil} = w, out), do: sink(w, out)

  defp processed(w, out) do
    {sealer, chunks} = Crypto.seal(w.sealer, out)
    sink(%{w | sealer: sealer}, chunks)
  end

  defp seal_last(%{sealer: nil} = w), do: w
  defp seal_last(w), do: sink(w, Crypto.seal_final(w.sealer))

  defp sink(w, data) do
    :ok = io(:file.write(w.fd, data))

    %{
      w
      | proc: :crypto.hash_update(w.proc, data),
        proc_size: w.proc_size + IO.iodata_length(data)
    }
  end

  defp io(:ok), do: :ok
  defp io({:error, reason}), do: throw({:io, reason})

  defp header(w, mhash, ctx) do
    {algo, level} = ctx.comp

    core =
      %{
        "formatVersion" => @version,
        "processedHash" => "sha256:" <> hex(:crypto.hash_final(w.proc)),
        "rawHash" => "sha256:" <> hex(:crypto.hash_final(w.raw)),
        "compression" => %{
          "compressed" => algo != :none,
          "compLevel" => level,
          "compAlgo" => Atom.to_string(algo)
        },
        "encrypted" => ctx.enc != nil,
        "critical" => Keyword.get(ctx.opts, :critical, []),
        "backupId" => ctx.id,
        "ketVersion" => ket_version(),
        "createdAt" => iso(ctx.started),
        "finishedAt" => iso(DateTime.utc_now()),
        "rawSize" => w.raw_size,
        "processedSize" => w.proc_size,
        "manifestHash" => "sha256:" <> mhash,
        "auth" => auth_name(ctx)
      }
      |> then(&if ctx.enc, do: Map.put(&1, "encryption", ctx.enc.meta), else: &1)

    %{
      "scope" => %{"kind" => "instance"},
      "schema" => %{},
      "contents" => %{},
      "cutAt" => iso(ctx.started),
      "consistency" => "strict"
    }
    |> Map.merge(stringify(lazy(Keyword.get(ctx.opts, :header, %{}))))
    |> Map.merge(core)
  end

  # header and manifest fields may be functions: values known only once the body is written (counts, consistency)
  defp lazy(f) when is_function(f, 0), do: f.()
  defp lazy(v), do: v

  defp auth_name(%{enc: %{}}), do: "dek"

  defp auth_name(ctx) do
    case {Keyword.get(ctx.opts, :keyring_auth, true), Ket.Vault.keys()} do
      {true, [{kid, _} | _]} -> "keyring:" <> kid
      _ -> "none"
    end
  end

  defp region(header, ctx) do
    json = canonical(header)
    n = byte_size(json)

    if n > @region - @prefix,
      do: refuse!(:invalid_input, "the backup header is #{n} bytes, over #{@region - @prefix}")

    prefix20 = <<@magic::binary, @version::16, 0::16, @region::32, n::32>>
    mac = mac(header["auth"], prefix20, json, ctx.enc && ctx.enc.dek)
    [prefix20, mac, json, <<0::size((@region - @prefix - n) * 8)>>]
  end

  defp mac("dek", prefix20, json, dek), do: hmac(Crypto.mac_key(dek), prefix20, json)

  defp mac("keyring:" <> kid, prefix20, json, _dek) do
    {_, key} = List.keyfind(Ket.Vault.keys(), kid, 0)
    hmac(Crypto.mac_key(key), prefix20, json)
  end

  defp mac("none", prefix20, json, _dek), do: :crypto.hash(:sha256, [prefix20, json])

  defp hmac(key, prefix20, json), do: :crypto.mac(:hmac, :sha256, key, [prefix20, json])

  # shortcut: keys sorted bytewise, which equals RFC 8785's UTF-16 order for the ASCII keys Ket writes, and the
  # header holds no floats (JCS number formatting); revisit if a non-ASCII key or a float is ever added
  defp canonical(term), do: Jason.encode!(ordered(term))

  defp ordered(%{} = map) when not is_struct(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), ordered(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(v), do: v

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(v), do: v

  defp ket_version, do: to_string(Application.spec(:ket, :vsn) || "0.0.0")

  defp iso(dt), do: dt |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  # --- reading the header ----------------------------------------------------------------------------------------

  @doc """
  Reads and validates the plaintext header without any key (13 §8.2 step 1–2). Returns `%{version, flags,
  region_size, header_len, mac, prefix, json, header}`. Option: `:allow_dev_format`.
  """
  @spec read_header(source(), keyword) :: {:ok, map()} | {:error, Ket.Error.t()}
  def read_header(src, opts \\ []), do: with_fd(src, &header!(&1, opts))

  @doc """
  Reads the header and checks its MAC when a key is at hand (the after-upload `header` verification of 13 §7.4,
  `backups.inspect`); the body is not read, so `src` may be just the header region. Returns the `verify/2` report.
  Options: `:passphrase`, `:allow_dev_format`.
  """
  @spec check_header(source(), keyword) :: {:ok, map()} | {:error, Ket.Error.t()}
  def check_header(src, opts \\ []) do
    with_fd(src, fn fd ->
      info = header!(fd, opts)
      report(info, authenticate!(info, opts, false), false)
    end)
  end

  @doc "The header without wrapped keys (what listings and Ops show)."
  @spec public_header(map()) :: map()
  def public_header(%{"encryption" => %{"recipients" => rs} = enc} = header) do
    rs = Enum.map(rs, &Map.delete(&1, "wrappedKey"))
    %{header | "encryption" => %{enc | "recipients" => rs}}
  end

  def public_header(header), do: header

  defp with_fd(src, fun) do
    case open_src(src) do
      {:ok, fd} ->
        try do
          {:ok, fun.(fd)}
        catch
          {:ketbak, %Ket.Error{} = e} -> {:error, e}
        after
          :file.close(fd)
        end

      {:error, _} = e ->
        e
    end
  end

  defp open_src({:binary, bin}), do: :file.open(bin, [:ram, :binary, :read])

  # the path is the operator's (CLI argument) or Ket's own staging file
  # sobelow_skip ["Traversal.FileModule"]
  defp open_src(path) when is_binary(path) do
    case :file.open(path, [:raw, :binary, :read]) do
      {:ok, fd} -> {:ok, fd}
      {:error, reason} -> {:error, io_error(path, reason)}
    end
  end

  defp header!(fd, opts) do
    first = pread!(fd, 0, 10)

    case first do
      <<@magic::binary, version::16>> ->
        check_version!(version, fd, opts)
        header_after_version!(fd, first, version, opts)

      <<_::binary-10>> ->
        refuse!(:backup_format_unknown, "not a .ketbak file (bad magic bytes)")

      _ ->
        refuse!(:backup_format_unknown, "not a .ketbak file (shorter than its prefix)")
    end
  end

  defp header_after_version!(fd, first, version, opts) do
    <<flags::16, region::32, n::32, mac::binary-32>> = exact!(fd, 10, 42)

    cond do
      flags != 0 ->
        refuse!(:backup_format_unknown, "flags #{flags} are set; this Ket knows none")

      region != @region ->
        refuse!(:backup_format_unknown, "region_size #{region}: format 1 uses #{@region}")

      n < 2 or n > region - @prefix ->
        refuse!(:backup_format_unknown, "header_len #{n} is out of bounds")

      true ->
        :ok
    end

    json = exact!(fd, @prefix, n)
    pad = exact!(fd, @prefix + n, region - @prefix - n)

    if pad != :binary.copy(<<0>>, byte_size(pad)),
      do: refuse!(:backup_hash_mismatch, "the header padding is not zero: the file was changed")

    prefix20 = binary_part(first <> <<flags::16, region::32, n::32>>, 0, 20)
    header = decode_header!(json)
    check_header!(header, version, opts)

    if header["auth"] == "none" and
         not :crypto.hash_equals(mac, :crypto.hash(:sha256, [prefix20, json])),
       do:
         refuse!(
           :backup_hash_mismatch,
           "the header checksum does not match: the file was changed"
         )

    %{
      version: version,
      flags: flags,
      region_size: region,
      header_len: n,
      mac: mac,
      prefix: prefix20,
      json: json,
      header: header
    }
  end

  defp check_version!(@version, _fd, _opts), do: :ok

  defp check_version!(v, _fd, opts) when v >= 0x8000 do
    if opts[:allow_dev_format],
      do: :ok,
      else:
        refuse!(
          :backup_format_unknown,
          "backup format #{v} is a development format (reserved range); --allow-dev-format opens it"
        )
  end

  defp check_version!(0, _fd, _opts),
    do: refuse!(:backup_format_unknown, "backup format 0 is not a valid version")

  defp check_version!(v, fd, _opts) do
    writer =
      case peek_ket_version(fd) do
        nil -> ""
        kv -> " (Ket #{kv})"
      end

    refuse!(
      :backup_format_too_new,
      "written with backup format #{v}#{writer}; this Ket reads up to #{@version}; upgrade Ket",
      %{format_version: v, reads_up_to: @version}
    )
  end

  # bytes 0..19 and `ketVersion` are frozen for every format version, so a newer file still names its writer
  defp peek_ket_version(fd) do
    with {:ok, <<_::binary-16, n::32>>} <- :file.pread(fd, 0, 20),
         true <- n <= @region - @prefix,
         {:ok, json} <- :file.pread(fd, @prefix, n),
         {:ok, %{"ketVersion" => kv}} when is_binary(kv) <- Jason.decode(json),
         true <- byte_size(kv) <= 64 do
      kv
    else
      _ -> nil
    end
  end

  defp decode_header!(json) do
    case Jason.decode(json) do
      {:ok, %{} = header} -> header
      _ -> refuse!(:backup_format_unknown, "the header is not a JSON object")
    end
  end

  defp check_header!(h, version, opts) do
    case @required -- Map.keys(h) do
      [] -> :ok
      missing -> refuse!(:backup_format_unknown, "the header misses #{Enum.join(missing, ", ")}")
    end

    unless h["formatVersion"] == version or opts[:allow_dev_format],
      do: refuse!(:backup_format_unknown, "formatVersion in the header differs from the prefix")

    check_critical!(h["critical"])
    check_fields!(h)
  end

  defp check_critical!(critical) when is_list(critical) do
    if Enum.all?(critical, &is_binary/1) do
      case critical -- @known_critical do
        [] ->
          :ok

        unknown ->
          refuse!(
            :backup_critical_unknown,
            "the backup needs header fields this Ket does not know: #{Enum.join(unknown, ", ")}",
            %{critical: unknown}
          )
      end
    else
      refuse!(:backup_format_unknown, "critical must list field names")
    end
  end

  defp check_critical!(_), do: refuse!(:backup_format_unknown, "critical must be a list")

  defp check_fields!(h) do
    bad =
      [
        {"processedHash", hash?(h["processedHash"])},
        {"rawHash", hash?(h["rawHash"])},
        {"manifestHash", hash?(h["manifestHash"])},
        {"rawSize", size?(h["rawSize"])},
        {"processedSize", size?(h["processedSize"])},
        {"compression", compression(h["compression"]) != :error},
        {"backupId", match?({:ok, _}, Ket.ID.decode(h["backupId"], "bkp"))},
        {"ketVersion", is_binary(h["ketVersion"])},
        {"scope", is_map(h["scope"])},
        {"schema", is_map(h["schema"])},
        {"encryption", encryption?(h)}
      ]
      |> Enum.reject(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    if bad != [],
      do: refuse!(:backup_format_unknown, "invalid header fields: #{Enum.join(bad, ", ")}")
  end

  defp hash?(h), do: is_binary(h) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, h)
  defp size?(n), do: is_integer(n) and n >= 0

  defp compression(%{"compressed" => c, "compLevel" => l, "compAlgo" => a})
       when a in ~w(zstd gzip none) and is_boolean(c) do
    algo = String.to_existing_atom(a)

    case Codec.normalize({algo, l}) do
      {:ok, _} when c == (algo != :none) -> algo
      _ -> :error
    end
  end

  defp compression(_), do: :error

  defp encryption?(%{"encrypted" => true, "auth" => "dek", "encryption" => enc})
       when is_map(enc) do
    enc["cipher"] == "aes-256-gcm-stream" and is_integer(enc["chunkSize"]) and
      enc["chunkSize"] in 1..@max_chunk and
      match?({:ok, <<_::binary-7>>}, Crypto.unb64(enc["noncePrefix"])) and
      is_list(enc["recipients"]) and enc["recipients"] != [] and
      Enum.all?(enc["recipients"], &recipient?/1)
  end

  defp encryption?(%{"encrypted" => false, "auth" => auth} = h) when is_binary(auth) do
    not Map.has_key?(h, "encryption") and
      (auth == "none" or match?("keyring:" <> <<_, _::binary>>, auth))
  end

  defp encryption?(_), do: false

  defp recipient?(%{"type" => "keyring", "kid" => kid, "wrappedKey" => w})
       when is_binary(kid) and is_binary(w),
       do: true

  defp recipient?(%{"type" => "passphrase", "kdf" => %{}, "wrappedKey" => w}) when is_binary(w),
    do: true

  defp recipient?(_), do: false

  # --- keys and the header MAC -----------------------------------------------------------------------------------

  # `need_key`: an encrypted file must be opened (deep reads); otherwise a missing key leaves the header unverified
  defp authenticate!(%{header: h} = info, opts, need_key) do
    case h["auth"] do
      "dek" -> auth_dek!(info, opts, need_key)
      "keyring:" <> kid -> auth_keyring!(info, kid)
      "none" -> %{auth: :unauthenticated, dek: nil, reason: "header not authenticated"}
    end
  end

  defp auth_dek!(%{header: h} = info, opts, need_key) do
    recipients = h["encryption"]["recipients"]

    case Crypto.unwrap(recipients, h["backupId"], opts[:passphrase]) do
      {:ok, dek} ->
        check_mac!(info, Crypto.mac_key(dek))
        %{auth: :verified, dek: dek, reason: nil}

      {:error, :no_recipient} when not need_key ->
        %{auth: :unverified, dek: nil, reason: "no key given: " <> recipients_hint(recipients)}

      {:error, :no_recipient} ->
        refuse!(
          :backup_key_failed,
          "no key opens this backup: " <> recipients_hint(recipients),
          %{reason: "no_key", passphrase: Enum.any?(recipients, &(&1["type"] == "passphrase"))}
        )

      {:error, {:kdf_limits, params}} ->
        refuse!(
          :backup_key_failed,
          "the passphrase KDF parameters exceed this reader's limits (Argon2id m ≤ 2 GiB, t ≤ 10, p ≤ 64)",
          %{kdf: params}
        )

      {:error, _} ->
        refuse!(
          :backup_key_failed,
          "no recipient opened the data key (wrong passphrase or keyring)"
        )
    end
  end

  defp recipients_hint(recipients) do
    kids = for %{"type" => "keyring", "kid" => kid} <- recipients, do: kid
    phrase? = Enum.any?(recipients, &(&1["type"] == "passphrase"))

    [
      kids != [] && "keyring kid #{Enum.join(kids, ", ")} is not configured",
      phrase? && "a passphrase opens it (KET_BACKUP_PASSPHRASE)"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
  end

  defp auth_keyring!(info, kid) do
    case List.keyfind(Ket.Vault.keys(), kid, 0) do
      {_, key} ->
        check_mac!(info, Crypto.mac_key(key))
        %{auth: :verified, dek: nil, reason: nil}

      nil ->
        %{auth: :unverified, dek: nil, reason: "keyring kid #{kid} is not configured"}
    end
  end

  defp check_mac!(info, key) do
    unless :crypto.hash_equals(info.mac, hmac(key, info.prefix, info.json)),
      do: refuse!(:backup_hash_mismatch, "the header MAC does not match: the header was changed")
  end

  # --- verifying and reading the body ----------------------------------------------------------------------------

  @doc """
  Verifies a backup (13 §9 `ket backup verify`). Without `deep: true`: the header, its MAC when a key is at hand,
  and `processedHash`/`processedSize` (no key needed). With `deep: true`: also decrypts and decompresses the body
  and checks every chunk tag, every entry hash and count, the manifest, `manifestHash`, `rawHash` and `rawSize`.
  Options: `:deep`, `:passphrase`, `:allow_dev_format`. Returns `%{header, auth, reason, deep, entries}`.
  """
  @spec verify(source(), keyword) :: {:ok, map()} | {:error, Ket.Error.t()}
  def verify(src, opts \\ []) do
    if opts[:deep] do
      with {:ok, n, report} <- reduce(src, 0, &count_entries/2, opts),
           do: {:ok, Map.put(report, :entries, n)}
    else
      with_fd(src, fn fd ->
        info = header!(fd, opts)
        auth = authenticate!(info, opts, false)
        {hash, size} = hash_body(fd, info.region_size, :crypto.hash_init(:sha256), 0)
        check_processed!(info.header, hash, size)
        report(info, auth, false)
      end)
    end
  end

  defp count_entries({:end, _, _}, n), do: n + 1
  defp count_entries(_event, n), do: n

  defp hash_body(fd, offset, h, size) do
    case :file.pread(fd, offset, @read) do
      {:ok, bin} ->
        hash_body(fd, offset + byte_size(bin), :crypto.hash_update(h, bin), size + byte_size(bin))

      :eof ->
        {:crypto.hash_final(h), size}

      {:error, reason} ->
        throw({:ketbak, io_error("backup", reason)})
    end
  end

  @doc """
  Reads the whole payload in one pass, calling `fun.(event, acc)` per frame (`Ket.Backups.Frames` events), after
  the header, the key and the header MAC checked out. Events of an entry are handed over as they are read, so a
  consumer that writes must treat the run as failed until `{:ok, acc, report}` comes back: the hashes of the
  whole body are known only at the end. Options as `verify/2`.
  """
  @spec reduce(source(), term(), (tuple(), term() -> term()), keyword) ::
          {:ok, term(), map()} | {:error, Ket.Error.t()}
  def reduce(src, acc, fun, opts \\ []) do
    result =
      with_fd(src, fn fd ->
        info = header!(fd, opts)
        auth = authenticate!(info, opts, true)
        acc = body!(fd, info, auth, acc, fun)
        {acc, report(info, auth, true)}
      end)

    case result do
      {:ok, {acc, report}} -> {:ok, acc, report}
      {:error, _} = e -> e
    end
  end

  defp report(info, auth, deep) do
    %{
      format_version: info.version,
      header: public_header(info.header),
      auth: auth.auth,
      reason: auth.reason,
      deep: deep
    }
  end

  defp body!(fd, %{header: h} = info, auth, acc, fun) do
    algo = compression(h["compression"])

    raw_emit = fn bin, {raw, size, parser, uacc} ->
      {parser, uacc} = Frames.feed(parser, bin, uacc, fun)
      {:crypto.hash_update(raw, bin), size + byte_size(bin), parser, uacc}
    end

    plain_emit = fn bin, {dec, racc} -> Codec.decompress(dec, bin, racc, raw_emit) end

    opener =
      if auth.dek do
        enc = h["encryption"]
        {:ok, prefix} = Crypto.unb64(enc["noncePrefix"])
        {:ok, id_bytes} = Ket.ID.decode(h["backupId"], "bkp")
        Crypto.opener(Crypto.content_key(auth.dek), id_bytes, prefix, enc["chunkSize"])
      end

    st = %{
      proc: :crypto.hash_init(:sha256),
      proc_size: 0,
      opener: opener,
      dacc: {Codec.decompressor(algo), {:crypto.hash_init(:sha256), 0, Frames.parser(), acc}}
    }

    st = guarded(fn -> read_body(fd, info.region_size, st, plain_emit) end)
    check_processed!(h, :crypto.hash_final(st.proc), st.proc_size)

    {_dec, {raw, raw_size, parser, acc}} =
      guarded(fn ->
        dacc = if st.opener, do: plain_emit.(Crypto.open_final(st.opener), st.dacc), else: st.dacc
        :ok = Codec.decompress_end(elem(dacc, 0))
        dacc
      end)

    check_raw!(h, :crypto.hash_final(raw), raw_size, guarded(fn -> Frames.finish(parser) end))
    acc
  end

  defp read_body(fd, offset, st, plain_emit) do
    case :file.pread(fd, offset, @read) do
      {:ok, bin} ->
        st = %{
          st
          | proc: :crypto.hash_update(st.proc, bin),
            proc_size: st.proc_size + byte_size(bin)
        }

        st =
          case st.opener do
            nil ->
              %{st | dacc: plain_emit.(bin, st.dacc)}

            opener ->
              {opener, dacc} = Crypto.open(opener, bin, st.dacc, plain_emit)
              %{st | opener: opener, dacc: dacc}
          end

        read_body(fd, offset + byte_size(bin), st, plain_emit)

      :eof ->
        st

      {:error, reason} ->
        throw({:ketbak, io_error("backup", reason)})
    end
  end

  defp guarded(fun) do
    fun.()
  catch
    {:chunk, i} ->
      refuse!(
        :backup_hash_mismatch,
        "encrypted chunk #{i} failed authentication: the body was changed, truncated, reordered or extended"
      )

    :corrupt ->
      refuse!(:backup_hash_mismatch, "the compressed body is corrupt")

    {:frames, message} ->
      refuse!(:backup_hash_mismatch, "payload: " <> message)
  end

  defp check_processed!(h, hash, size) do
    unless h["processedHash"] == "sha256:" <> hex(hash) and h["processedSize"] == size,
      do: refuse!(:backup_hash_mismatch, "processedHash does not match the body")
  end

  defp check_raw!(h, hash, size, manifest_hash) do
    unless h["rawHash"] == "sha256:" <> hex(hash) and h["rawSize"] == size,
      do: refuse!(:backup_hash_mismatch, "rawHash does not match the payload")

    unless h["manifestHash"] == "sha256:" <> manifest_hash,
      do: refuse!(:backup_hash_mismatch, "manifestHash does not match the manifest")
  end

  # --- helpers ---------------------------------------------------------------------------------------------------

  defp pread!(fd, offset, n) do
    case :file.pread(fd, offset, n) do
      {:ok, bin} -> bin
      :eof -> ""
      {:error, reason} -> throw({:ketbak, io_error("backup", reason)})
    end
  end

  defp exact!(fd, offset, n) do
    case pread!(fd, offset, n) do
      <<_::binary-size(^n)>> = bin -> bin
      _ -> refuse!(:backup_format_unknown, "the file ends inside its header region")
    end
  end

  defp refuse!(code, message, details \\ %{}),
    do: throw({:ketbak, Ket.Error.new(code, message, details)})

  defp io_error(path, reason),
    do:
      Ket.Error.new(
        :not_found,
        "#{Path.basename(to_string(path))}: #{:file.format_error(reason)}"
      )

  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
