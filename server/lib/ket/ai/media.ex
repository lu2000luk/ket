defmodule Ket.AI.Media do
  @moduledoc """
  Generated media outputs (04 §24.8, #141): the env media settings, storing outputs in `Ket.Storage`, serving them
  at `GET /ai/v1/outputs/{air_id}/{index}` and their retention.

  Settings live in the environment's `settings` JSON under `"ai"` (next to the logging settings of #79):
  `store_media` (boolean, default false), `media_retention_days` (1..3650, default 30) and `media_max_bytes`
  (default 512 MB per object). Objects are at `<org>/<prj>/<env>/ai-media/<yyyy>/<mm>/<air_id>/<index>.<ext>`
  (the month of the request id, a UUIDv7) plus `<air_id>/manifest.json` (`key_id`, `key_kind`, `outputs`), which
  says who may read them: any `sk` key of the environment, or the `vk` key that made the request.

  shortcut: only base64 outputs are stored; an upstream `url` output (OpenAI dall-e) stays with the provider, and
  its expiry. Fetch it through `Ket.Egress` here if owners want those kept too.
  """
  alias Ket.AI.Usage
  alias Ket.{Error, Storage}

  @defaults %{store: false, retention_days: 30, max_bytes: 512 * 1_048_576}
  @kind "ai-media"

  @doc "The defaults."
  def defaults, do: @defaults

  @doc "The effective media settings of an environment's `settings` JSON (invalid values fall back to defaults)."
  @spec settings(map() | nil) :: %{
          store: boolean(),
          retention_days: pos_integer(),
          max_bytes: pos_integer()
        }
  def settings(%{"ai" => %{} = s}) do
    %{
      store: s["store_media"] == true,
      retention_days:
        case s["media_retention_days"] do
          n when is_integer(n) and n in 1..3650 -> n
          _ -> @defaults.retention_days
        end,
      max_bytes:
        case s["media_max_bytes"] do
          n when is_integer(n) and n > 0 -> n
          _ -> @defaults.max_bytes
        end
    }
  end

  def settings(_), do: @defaults

  @doc """
  Post-processes an OpenAI images answer (04 §24.3). `opts`: `media` (`settings/1`), `scope` (`org_id`,
  `project_id`, `env_id`), `rid`, `key_id`, `key_kind`, `want_url` (the client asked for `response_format: url`),
  `base_url` (the public URL the output links start with).

  With storage on, every `b64_json` output is stored (larger than `max_bytes`: not stored, `not_stored:
  "too_large"`), and with `want_url` the stored ones are answered as `{url}` links to `/ai/v1/outputs`. Returns
  `{body, info}`: `info` has `count` (images returned), `outputs` (`index`, `mime`, `bytes`, `ref` or
  `not_stored`), `media_bytes` and the answer's `usage` map. A body of another shape is returned unchanged.
  """
  @spec images(binary(), map()) :: {binary(), map()}
  def images(body, opts) do
    case Usage.decode(body) do
      %{"data" => data} = doc when is_list(data) ->
        outputs = for {item, i} <- Enum.with_index(data), do: describe(item, i)
        info = %{count: length(data), outputs: outputs, usage: usage(doc)}
        info = Map.put(info, :media_bytes, outputs |> Enum.map(& &1.bytes) |> Enum.sum())

        if opts.media.store and Enum.any?(outputs, &(&1.bytes > 0)),
          do: store(doc, data, info, opts),
          else: {body, info}

      _ ->
        {body, %{count: 0, outputs: [], media_bytes: 0, usage: nil}}
    end
  end

  defp usage(%{"usage" => %{} = u}), do: u
  defp usage(_), do: nil

  # sizes without decoding: base64 is 4 chars per 3 bytes, less the padding
  defp describe(%{"b64_json" => b64}, i) when is_binary(b64) do
    pad =
      if String.ends_with?(b64, "=="),
        do: 2,
        else: if(String.ends_with?(b64, "="), do: 1, else: 0)

    %{index: i, mime: nil, bytes: max(div(byte_size(b64) * 3, 4) - pad, 0)}
  end

  defp describe(_item, i), do: %{index: i, mime: nil, bytes: 0}

  defp store(doc, data, info, opts) do
    at = time(opts.rid)

    {items, outputs} =
      data
      |> Enum.zip(info.outputs)
      |> Enum.map(fn {item, out} -> store_one(item, out, at, opts) end)
      |> Enum.unzip()

    manifest = %{
      "key_id" => opts.key_id,
      "key_kind" => to_string(opts.key_kind),
      "outputs" =>
        for(
          o <- outputs,
          do: %{"index" => o.index, "mime" => o.mime, "bytes" => o.bytes, "ref" => o[:ref]}
        )
    }

    # output links need the manifest: without it nothing counts as stored and the answer keeps base64
    {items, outputs} =
      case Storage.put(key(opts.scope, opts.rid, "manifest", "json", at), Jason.encode!(manifest)) do
        {:ok, _} -> {items, outputs}
        _ -> {data, for(o <- outputs, do: o |> Map.delete(:ref) |> Map.put(:not_stored, "error"))}
      end

    info = %{info | outputs: outputs}

    if items == data,
      do: {IO.iodata_to_binary(:json.encode(doc)), info},
      else: {IO.iodata_to_binary(:json.encode(%{doc | "data" => items})), info}
  end

  defp store_one(%{"b64_json" => b64} = item, out, at, opts) when is_binary(b64) do
    with {:ok, bin} <- Base.decode64(b64, ignore: :whitespace),
         true <- byte_size(bin) <= opts.media.max_bytes || :too_large,
         {mime, ext} = sniff(bin),
         k = key(opts.scope, opts.rid, Integer.to_string(out.index), ext, at),
         {:ok, _} <- Storage.put(k, bin) do
      out = %{out | mime: mime, bytes: byte_size(bin)} |> Map.put(:ref, k)

      item =
        if opts.want_url,
          do:
            item
            |> Map.delete("b64_json")
            |> Map.put("url", "#{opts.base_url}/ai/v1/outputs/#{opts.rid}/#{out.index}"),
          else: item

      {item, out}
    else
      :too_large -> {item, Map.put(out, :not_stored, "too_large")}
      _ -> {item, Map.put(out, :not_stored, "error")}
    end
  end

  defp store_one(item, out, _at, _opts), do: {item, out}

  @doc "The mime type and file extension of a media payload, from its first bytes."
  @spec sniff(binary()) :: {String.t(), String.t()}
  def sniff(<<0x89, "PNG", _::binary>>), do: {"image/png", "png"}
  def sniff(<<0xFF, 0xD8, _::binary>>), do: {"image/jpeg", "jpg"}
  def sniff(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: {"image/webp", "webp"}
  def sniff(<<"GIF8", _::binary>>), do: {"image/gif", "gif"}
  def sniff(<<_::binary-size(4), "ftypqt", _::binary>>), do: {"video/quicktime", "mov"}
  def sniff(<<_::binary-size(4), "ftyp", _::binary>>), do: {"video/mp4", "mp4"}
  def sniff(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: {"video/webm", "webm"}
  def sniff(_), do: {"application/octet-stream", "bin"}

  @doc """
  Stores the file at `path` as output `index` of request `rid` (04 §24.8, a video job's copy): `{:ok, %{mime, bytes,
  ref}}`. The mime type is sniffed from the first bytes, else `mime`.
  """
  @spec store_file(map(), String.t(), non_neg_integer(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  # `path` is a temp file Ket.AI.Videos wrote, never request input
  # sobelow_skip ["Traversal.FileModule"]
  def store_file(scope, rid, index, path, mime) do
    head =
      case File.open(path, [:read, :binary], &IO.binread(&1, 16)) do
        {:ok, b} when is_binary(b) -> b
        _ -> ""
      end

    {sniffed, ext} = sniff(head)
    mime = if sniffed == "application/octet-stream" and is_binary(mime), do: mime, else: sniffed
    k = key(scope, rid, Integer.to_string(index), ext, time(rid))

    with {:ok, _} <- Storage.put(k, File.stream!(path, 65_536)),
         do: {:ok, %{mime: mime, bytes: File.stat!(path).size, ref: k}}
  end

  @doc """
  Writes the manifest of request `rid` (who may read its outputs at `/ai/v1/outputs`): `outputs` are maps with
  `index`, `mime`, `bytes` and `ref` (atom or string keys).
  """
  @spec put_manifest(map(), String.t(), String.t(), atom() | String.t(), [map()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def put_manifest(scope, rid, key_id, key_kind, outputs) do
    manifest = %{
      "key_id" => key_id,
      "key_kind" => to_string(key_kind),
      "outputs" =>
        for(
          o <- outputs,
          do: %{
            "index" => o[:index] || o["index"],
            "mime" => o[:mime] || o["mime"],
            "bytes" => o[:bytes] || o["bytes"],
            "ref" => o[:ref] || o["ref"]
          }
        )
    }

    Storage.put(key(scope, rid, "manifest", "json", time(rid)), Jason.encode!(manifest))
  end

  @doc "Deletes every stored output of request `rid` and its manifest. Returns how many objects it removed."
  @spec delete_outputs(map(), String.t()) :: non_neg_integer()
  def delete_outputs(scope, rid) do
    # the request's folder: `<…>/ai-media/<yyyy>/<mm>/<air_id>/`
    prefix = scope |> key(rid, "x", "bin", time(rid)) |> String.replace_suffix("/x.bin", "")

    case Storage.list(prefix, limit: 10_000) do
      {:ok, keys} -> Enum.count(keys, &(Storage.delete(&1) == :ok))
      {:error, _} -> 0
    end
  end

  defp key(scope, rid, name, ext, at), do: Storage.key(scope, @kind, rid <> "/" <> name, ext, at)

  # the request id is a UUIDv7: its first 48 bits are the unix milliseconds
  defp time(rid) do
    case ms(rid) do
      nil -> DateTime.utc_now()
      ms -> DateTime.from_unix!(ms, :millisecond)
    end
  end

  defp ms(rid) do
    case Ket.ID.decode(rid, "air") do
      {:ok, <<ms::48, _::80>>} -> ms
      _ -> nil
    end
  end

  @doc """
  A stored output for `auth` (`kind`, `key_id`) in `scope`: `{:ok, mime, {:file, path} | {:data, binary}}`.
  `not_found` when the id, the index or the object is unknown, or a `vk` key other than the creator asks.
  """
  @spec output(map(), String.t(), String.t(), map()) ::
          {:ok, String.t(), {:file, String.t()} | {:data, binary()}} | {:error, Error.t()}
  def output(scope, rid, index, auth) do
    with at when at != nil <- ms(rid),
         {i, ""} when i >= 0 <- Integer.parse(index),
         at = DateTime.from_unix!(at, :millisecond),
         {:ok, raw} <- Storage.get(key(scope, rid, "manifest", "json", at)),
         {:ok, %{"outputs" => outs} = m} when is_list(outs) <- Jason.decode(raw),
         true <- auth.kind == :sk or (auth.kind == :vk and m["key_id"] == auth.key_id),
         %{"ref" => ref, "mime" => mime} when is_binary(ref) <-
           Enum.find(outs, &(&1["index"] == i)) do
      source(ref, mime)
    else
      _ -> not_found()
    end
  end

  # a local file is served from disk, anything else is read whole
  defp source(ref, mime) do
    case Storage.local_path(ref) do
      {:ok, path} ->
        if File.regular?(path), do: {:ok, mime, {:file, path}}, else: not_found()

      {:error, _} ->
        case Storage.get(ref) do
          {:ok, bin} -> {:ok, mime, {:data, bin}}
          _ -> not_found()
        end
    end
  end

  defp not_found, do: {:error, Error.new(:not_found, "no such output")}

  @doc """
  Deletes the stored media of every environment past its `media_retention_days` (the request id's time). Opts:
  `now` (unix ms, tests). Returns how many objects it removed.
  """
  @spec prune(keyword()) :: {:ok, non_neg_integer()}
  def prune(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)

    n =
      for org <- Ket.Tenancy.list_orgs(),
          prj <- Ket.Tenancy.list_projects(org.id),
          env <- Ket.Tenancy.list_environments(prj.id),
          reduce: 0 do
        acc -> acc + prune_env(%{org_id: org.id, project_id: prj.id, env_id: env.id}, env, now)
      end

    {:ok, n}
  end

  # shortcut: lists at most 100 000 objects per env and run (oldest months first); the next run takes the rest
  defp prune_env(scope, env, now) do
    cutoff = now - settings(env.settings).retention_days * 86_400_000
    prefix = Enum.join([scope.org_id, scope.project_id, scope.env_id, @kind], "/")

    case Storage.list(prefix, limit: 100_000) do
      {:ok, keys} ->
        Enum.count(keys, &(expired?(&1, cutoff) and Storage.delete(&1) == :ok))

      {:error, _} ->
        0
    end
  end

  defp expired?(k, cutoff) do
    case k |> String.split("/") |> Enum.find(&String.starts_with?(&1, "air_")) |> ms() do
      ms when is_integer(ms) -> ms < cutoff
      _ -> false
    end
  end
end
