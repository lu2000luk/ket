defmodule Ket.Backups.Frames do
  @moduledoc """
  The raw payload of a `.ketbak` file (13 §5.4): frames `type:u8, len:u32 BE, data[len]`.

  | type | name | data |
  |---|---|---|
  | `0x01` | `ENTRY_BEGIN` | JSON `{path, codec, ...}`; `codec` is `etf` (table rows) or `raw` (file bytes) |
  | `0x02` | `DATA` | ≤ 1 MiB: `etf` = `:erlang.term_to_binary({:rows, [[v, ...], ...]})`, `raw` = the bytes |
  | `0x03` | `ENTRY_END` | JSON `{bytes, sha256, rows?, ...}`: the entry's DATA bytes and their SHA-256 |
  | `0x04` | `MANIFEST` | JSON `{entries: [{path, bytes, sha256, rows?}], ...}`; its SHA-256 is the header's `manifestHash` |
  | `0x00` | `END` | empty; anything after it is an error |

  `encode_entry/3` writes one entry; `parser/0` + `feed/4` + `finish/1` read a stream of any chunking, check every
  entry's counts and hash, the manifest against the entries seen and the END frame, and hand each frame to a
  callback as `{:begin, meta}`, `{:rows, meta, rows}`, `{:data, meta, binary}`, `{:end, meta, end_meta}` and
  `{:manifest, manifest}`. A violation throws `{:frames, message}`.
  """

  @begin 0x01
  @data 0x02
  @entry_end 0x03
  @manifest 0x04
  @end_frame 0x00
  @max_data 1_048_576
  @max_json 1_048_576
  # the manifest lists every entry (one per object), so it may be larger than a data frame
  @max_manifest 64 * 1_048_576

  @doc "The largest DATA frame."
  @spec max_data() :: pos_integer()
  def max_data, do: @max_data

  @doc "One frame as iodata."
  @spec frame(byte(), iodata()) :: iodata()
  def frame(type, data), do: [<<type, IO.iodata_length(data)::32>>, data]

  @doc "The END frame."
  @spec end_frame() :: binary()
  def end_frame, do: <<@end_frame, 0::32>>

  @doc "The MANIFEST frame and its SHA-256 hex."
  @spec manifest_frame(map()) :: {iodata(), String.t()}
  def manifest_frame(manifest) do
    json = Jason.encode!(manifest)
    {frame(@manifest, json), hex(:crypto.hash(:sha256, json))}
  end

  @doc """
  Writes one entry `%{begin: map, data: Enumerable.t(), end_meta: map}` (`end_meta` optional; data items are binaries or
  `{:rows, rows}`) through `push.(iodata, acc)`. Returns `{acc, summary}`; the summary goes into the manifest.
  """
  @spec encode_entry(map(), term(), (iodata(), term() -> term())) :: {term(), map()}
  def encode_entry(%{begin: begin} = entry, acc, push) do
    begin = stringify(begin)
    path = begin["path"]

    unless is_binary(path) and path != "",
      do: raise(ArgumentError, "a backup entry needs a path")

    codec = begin["codec"] || if(begin["table"], do: "etf", else: "raw")
    begin = Map.put(begin, "codec", codec)
    acc = push.(frame(@begin, Jason.encode!(begin)), acc)
    init = {acc, :crypto.hash_init(:sha256), 0, 0}

    {acc, h, bytes, rows} =
      Enum.reduce(Map.get(entry, :data, []), init, &push_data(codec, &1, &2, push))

    # `end_meta` may be a function: values known only once the data was read (a sampled checksum)
    extra =
      case Map.get(entry, :end_meta, %{}) do
        f when is_function(f, 0) -> stringify(f.())
        m -> stringify(m)
      end

    summary =
      %{"path" => path, "bytes" => bytes, "sha256" => "sha256:" <> hex(:crypto.hash_final(h))}
      |> then(&if codec == "etf", do: Map.put(&1, "rows", rows), else: &1)
      |> Map.merge(Map.take(extra, ["sample"]))

    end_meta = Map.merge(extra, Map.delete(summary, "path"))
    {push.(frame(@entry_end, Jason.encode!(end_meta)), acc), summary}
  end

  defp push_data("etf", {:rows, rows}, state, push) when is_list(rows) do
    rows |> row_batches() |> Enum.reduce(state, &push_bin(&1, &2, push, length(&1)))
  end

  defp push_data("raw", bin, state, push) when is_binary(bin) do
    bin |> pieces([]) |> Enum.reduce(state, &push_bin(&1, &2, push, 0))
  end

  defp push_data(codec, item, _state, _push),
    do: raise(ArgumentError, "a #{codec} entry cannot hold #{inspect(item, limit: 3)}")

  defp push_bin(rows, state, push, n) when is_list(rows),
    do: push_bin(:erlang.term_to_binary({:rows, rows}), state, push, n)

  defp push_bin(bin, {acc, h, bytes, count}, push, n) do
    {push.(frame(@data, bin), acc), :crypto.hash_update(h, bin), bytes + byte_size(bin),
     count + n}
  end

  # a batch whose encoding exceeds a DATA frame is halved until it fits
  defp row_batches([]), do: []

  defp row_batches(rows) do
    size = :erlang.external_size({:rows, rows})

    cond do
      size <= @max_data ->
        [rows]

      match?([_], rows) ->
        raise ArgumentError, "one row exceeds #{@max_data} bytes"

      true ->
        {a, b} = Enum.split(rows, div(length(rows), 2))
        row_batches(a) ++ row_batches(b)
    end
  end

  defp pieces(bin, acc) when byte_size(bin) > @max_data do
    <<piece::binary-size(@max_data), rest::binary>> = bin
    pieces(rest, [piece | acc])
  end

  defp pieces("", acc), do: Enum.reverse(acc)
  defp pieces(bin, acc), do: Enum.reverse([bin | acc])

  # --- reading --------------------------------------------------------------------------------------------------

  @doc "A fresh parser."
  @spec parser() :: map()
  def parser, do: %{buf: "", phase: :top, summaries: [], manifest_hash: nil}

  @doc "Feeds raw payload bytes; calls `fun.(event, acc)` per frame."
  @spec feed(map(), binary(), term(), (tuple(), term() -> term())) :: {map(), term()}
  def feed(st, bin, acc, fun), do: parse(%{st | buf: st.buf <> bin}, acc, fun)

  @doc "Checks the stream ended with END and nothing else; returns the manifest hash (hex)."
  @spec finish(map()) :: String.t()
  def finish(%{phase: :ended, buf: "", manifest_hash: h}), do: h
  def finish(%{phase: :ended}), do: fail("bytes after the END frame")
  def finish(_st), do: fail("the payload ends before its END frame (truncated)")

  defp parse(%{phase: :ended, buf: buf}, _acc, _fun) when buf != "",
    do: fail("bytes after the END frame")

  defp parse(%{buf: <<type, len::32, rest::binary>>} = st, acc, fun) do
    check_len(type, len)

    case rest do
      <<data::binary-size(^len), tail::binary>> ->
        {st, acc} = handle(type, data, %{st | buf: tail}, acc, fun)
        parse(st, acc, fun)

      _ ->
        {st, acc}
    end
  end

  defp parse(st, acc, _fun), do: {st, acc}

  defp check_len(t, len) when t in [@begin, @entry_end] and len <= @max_json, do: :ok
  defp check_len(@data, len) when len <= @max_data, do: :ok
  defp check_len(@manifest, len) when len <= @max_manifest, do: :ok
  defp check_len(@end_frame, 0), do: :ok
  defp check_len(t, len) when t in 0..4, do: fail("frame #{t} of #{len} bytes is out of bounds")
  defp check_len(t, _len), do: fail("unknown frame type #{t}")

  defp handle(@begin, data, %{phase: :top} = st, acc, fun) do
    meta = json!(data, "ENTRY_BEGIN")

    unless is_binary(meta["path"]) and meta["codec"] in ["etf", "raw"],
      do: fail("ENTRY_BEGIN needs a path and a codec of etf or raw")

    entry = %{meta: meta, h: :crypto.hash_init(:sha256), bytes: 0, rows: 0}
    {%{st | phase: {:entry, entry}}, fun.({:begin, meta}, acc)}
  end

  defp handle(@data, data, %{phase: {:entry, e}} = st, acc, fun) do
    {event, n} =
      case e.meta["codec"] do
        "etf" -> rows!(data, e.meta)
        "raw" -> {{:data, e.meta, data}, 0}
      end

    e = %{
      e
      | h: :crypto.hash_update(e.h, data),
        bytes: e.bytes + byte_size(data),
        rows: e.rows + n
    }

    {%{st | phase: {:entry, e}}, fun.(event, acc)}
  end

  defp handle(@entry_end, data, %{phase: {:entry, e}} = st, acc, fun) do
    end_meta = json!(data, "ENTRY_END")
    summary = summary(e)

    if Map.take(end_meta, Map.keys(summary) -- ["path"]) != Map.delete(summary, "path"),
      do: fail("entry #{e.meta["path"]}: counts or sha256 differ from its data")

    # the writer's sampled checksum is listed in the manifest too (#251)
    summary = Map.merge(summary, Map.take(end_meta, ["sample"]))
    st = %{st | phase: :top, summaries: [summary | st.summaries]}
    {st, fun.({:end, e.meta, end_meta}, acc)}
  end

  defp handle(@manifest, data, %{phase: :top} = st, acc, fun) do
    manifest = json!(data, "MANIFEST")

    unless listed?(manifest["entries"], Enum.reverse(st.summaries)),
      do: fail("the manifest does not list the entries of the payload")

    hash = hex(:crypto.hash(:sha256, data))

    {%{st | phase: :manifest, manifest_hash: hash, summaries: []},
     fun.({:manifest, manifest}, acc)}
  end

  defp handle(@end_frame, _data, %{phase: :manifest} = st, acc, _fun),
    do: {%{st | phase: :ended}, acc}

  defp handle(type, _data, st, _acc, _fun),
    do: fail("frame #{type} is out of order (#{phase_name(st.phase)})")

  # a manifest entry may leave out the sample (files written before #251)
  defp listed?(entries, summaries)
       when is_list(entries) and length(entries) == length(summaries) do
    Enum.zip(entries, summaries)
    |> Enum.all?(fn {m, s} ->
      is_map(m) and Map.delete(m, "sample") == Map.delete(s, "sample") and
        m["sample"] in [nil, s["sample"]]
    end)
  end

  defp listed?(_entries, _summaries), do: false

  defp phase_name({:entry, e}), do: "inside entry #{e.meta["path"]}"
  defp phase_name(p), do: Atom.to_string(p)

  defp summary(e) do
    base = %{
      "path" => e.meta["path"],
      "bytes" => e.bytes,
      "sha256" => "sha256:" <> hex(:crypto.hash_final(e.h))
    }

    if e.meta["codec"] == "etf", do: Map.put(base, "rows", e.rows), else: base
  end

  # Ket never writes compressed ETF (tag 80); refused so a 1 MiB frame cannot inflate to GiBs of terms
  defp rows!(<<131, 80, _::binary>>, meta),
    do: fail("entry #{meta["path"]}: a DATA frame holds compressed ETF")

  # `[:safe]`: no new atoms or external funs; the shape is checked before use
  # sobelow_skip ["Misc.BinToTerm"]
  defp rows!(data, meta) do
    case :erlang.binary_to_term(data, [:safe]) do
      {:rows, rows} when is_list(rows) -> {{:rows, meta, rows}, length(rows)}
      _ -> fail("entry #{meta["path"]}: a DATA frame is not a row batch")
    end
  rescue
    ArgumentError -> fail("entry #{meta["path"]}: a DATA frame is not valid ETF")
  end

  defp json!(data, what) do
    case Jason.decode(data) do
      {:ok, %{} = map} -> map
      _ -> fail("#{what} is not a JSON object")
    end
  end

  defp fail(message), do: throw({:frames, message})

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
