defmodule KetSdk.Flags.Hash do
  @moduledoc """
  A copy of the server module of the same name under `server/lib/ket/flags` (same licence); keep them in step.

  Bucketing hash (05 §4.1, normative): MurmurHash3 x86_32 with seed 0 over the UTF-8 bytes of
  `"ket1." <> salt <> "." <> purpose <> "." <> unit`, bucket = `floor(h * 100000 / 2^32)` in `0..99_999`.
  Vectors: `packages/flag-vectors/hash.json`.
  """
  import Bitwise

  @mask 0xFFFFFFFF
  @c1 0xCC9E2D51
  @c2 0x1B873593

  @doc "MurmurHash3 x86_32 of `data` (unsigned 32-bit)."
  @spec murmur3(binary(), non_neg_integer()) :: non_neg_integer()
  def murmur3(data, seed \\ 0) when is_binary(data),
    do: data |> blocks(seed) |> bxor(byte_size(data)) |> fmix()

  @doc "`purpose` is `r` (rollout), `v` (variant), `l` (layer) or `b` (KEX `bucket()`)."
  @spec bucket(String.t(), String.t(), String.t()) :: 0..99_999
  def bucket(salt, purpose, unit),
    do: div(murmur3("ket1." <> salt <> "." <> purpose <> "." <> unit) * 100_000, 0x100000000)

  defp blocks(<<k::little-32, rest::binary>>, h) do
    h = bxor(h, scramble(k)) |> rotl(13)
    blocks(rest, h * 5 + 0xE6546B64 &&& @mask)
  end

  defp blocks(<<>>, h), do: h
  defp blocks(<<a>>, h), do: bxor(h, scramble(a))
  defp blocks(<<a, b>>, h), do: bxor(h, scramble(a ||| b <<< 8))
  defp blocks(<<a, b, c>>, h), do: bxor(h, scramble(a ||| b <<< 8 ||| c <<< 16))

  defp scramble(k), do: (k * @c1 &&& @mask) |> rotl(15) |> Kernel.*(@c2) |> band(@mask)

  defp rotl(x, r), do: (x <<< r ||| x >>> (32 - r)) &&& @mask

  defp fmix(h) do
    h = bxor(h, h >>> 16)
    h = h * 0x85EBCA6B &&& @mask
    h = bxor(h, h >>> 13)
    h = h * 0xC2B2AE35 &&& @mask
    bxor(h, h >>> 16)
  end
end
