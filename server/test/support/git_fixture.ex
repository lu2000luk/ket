defmodule Ket.GitFixture do
  @moduledoc false
  # Builds git objects, packs (whole, OFS_DELTA, REF_DELTA) and smart-HTTP request bodies for Ket.Git tests.
  use Boundary, check: [in: false, out: false]

  import Bitwise

  alias Ket.Git.{Object, Pack, PktLine}

  def blob(text), do: {:blob, text}

  def tree(entries), do: {:tree, Object.encode_tree(entries)}

  def commit(tree_sha, parents, message, time \\ 1_700_000_000) do
    ident = Object.ident("Ada", "ada@example.com", time)

    {:commit,
     Object.encode_commit(%{
       tree: tree_sha,
       parents: parents,
       author: ident,
       committer: ident,
       message: message
     })}
  end

  def sha({type, body}), do: Object.sha(type, body)

  @doc "A whole-object pack entry."
  def whole({type, body}), do: Pack.entry_header(type, byte_size(body)) <> :zlib.compress(body)

  @doc "An OFS_DELTA entry whose base starts `distance` bytes before this entry."
  def ofs_delta(distance, delta),
    do: header(6, byte_size(delta)) <> ofs(distance) <> :zlib.compress(delta)

  @doc "A REF_DELTA entry against `base_sha`."
  def ref_delta(base_sha, delta),
    do: header(7, byte_size(delta)) <> base_sha <> :zlib.compress(delta)

  @doc "A delta turning `base` into `base <> suffix` (one copy, inserts of ≤ 127 bytes)."
  def append_delta(base, suffix) do
    copy =
      if base == "",
        do: "",
        else: <<0x80 ||| 0x10 ||| 0x20 ||| 0x40, byte_size(base)::little-24>>

    varint(byte_size(base)) <>
      varint(byte_size(base) + byte_size(suffix)) <> copy <> IO.iodata_to_binary(chunks(suffix))
  end

  defp chunks(<<>>), do: []

  defp chunks(bin) do
    n = min(127, byte_size(bin))
    <<chunk::binary-size(^n), rest::binary>> = bin
    [<<n>>, chunk | chunks(rest)]
  end

  @doc "A pack (v2) of already encoded entries, with its trailer."
  def pack(entries) do
    body = IO.iodata_to_binary(["PACK", <<2::32, length(entries)::32>> | entries])
    body <> :crypto.hash(:sha, body)
  end

  @doc "A pack of whole objects."
  def pack_of(objects), do: pack(Enum.map(objects, &whole/1))

  defp header(code, size) do
    first = code <<< 4 ||| (size &&& 0x0F)
    rest = size >>> 4
    if rest == 0, do: <<first>>, else: <<first ||| 0x80>> <> size_bytes(rest)
  end

  defp size_bytes(n) when n < 0x80, do: <<n>>
  defp size_bytes(n), do: <<(n &&& 0x7F) ||| 0x80>> <> size_bytes(n >>> 7)

  defp ofs(n), do: ofs(n >>> 7, <<n &&& 0x7F>>)
  defp ofs(0, acc), do: acc
  defp ofs(n, acc), do: ofs((n - 1) >>> 7, <<0x80 ||| (n - 1 &&& 0x7F)>> <> acc)

  defp varint(n) when n < 0x80, do: <<n>>
  defp varint(n), do: <<(n &&& 0x7F) ||| 0x80>> <> varint(n >>> 7)

  @zero String.duplicate("0", 40)

  @doc "A receive-pack request body: commands `{old | nil, new | nil, ref}`, capabilities, push options, pack."
  def push_body(commands, opts \\ []) do
    caps = Keyword.get(opts, :caps, "report-status side-band-64k push-options")
    options = Keyword.get(opts, :options, [])
    pack = Keyword.get(opts, :pack, "")

    lines =
      commands
      |> Enum.with_index()
      |> Enum.map(fn {{old, new, ref}, i} ->
        line = [hex(old), " ", hex(new), " ", ref]
        PktLine.line(if i == 0, do: [line, 0, caps], else: line)
      end)

    opt_lines =
      if String.contains?(caps, "push-options"),
        do: [Enum.map(options, &PktLine.line/1), PktLine.flush()],
        else: []

    IO.iodata_to_binary([lines, PktLine.flush(), opt_lines, pack])
  end

  defp hex(nil), do: @zero
  defp hex(sha), do: Object.hex(sha)

  @doc "Data pkt-lines of a body (side-band 1 unwrapped when `band: true`), as lines without newlines."
  def lines(body, opts \\ []) do
    packets = packets(body, [])

    if opts[:band] do
      inner = for {:data, <<1, d::binary>>} <- packets, into: "", do: d
      for {:data, d} <- packets(inner, []), do: String.trim_trailing(d, "\n")
    else
      for {:data, d} <- packets, do: String.trim_trailing(d, "\n")
    end
  end

  @doc "Side-band 2 (progress) text of a body."
  def progress(body), do: for({:data, <<2, d::binary>>} <- packets(body, []), into: "", do: d)

  @doc "Side-band 1 bytes of a fetch response after the `packfile` line (the pack)."
  def packfile(body) do
    packets = packets(body, [])
    rest = Enum.drop_while(packets, &(&1 != {:data, "packfile\n"}))
    for {:data, <<1, d::binary>>} <- rest, into: "", do: d
  end

  def packets("", acc), do: Enum.reverse(acc)

  def packets(bin, acc) do
    case PktLine.next(bin) do
      {pkt, rest} -> packets(rest, [pkt | acc])
      _ -> Enum.reverse(acc)
    end
  end
end
