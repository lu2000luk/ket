defmodule Ket.Git.PktLine do
  @moduledoc """
  pkt-line framing (gitprotocol-common): a 4-hex-digit length (including itself) then the payload; `0000` flush,
  `0001` delim, `0002` response-end. Payloads are at most 65516 bytes. `side_band/2` frames side-band-64k data.
  """

  @max_payload 65_516
  # side-band-64k: one band byte inside a pkt-line payload
  @band_chunk @max_payload - 1

  @type pkt :: {:data, binary()} | :flush | :delim | :response_end

  def flush, do: "0000"
  def delim, do: "0001"

  @doc "One data pkt-line (`data` ≤ 65516 bytes)."
  @spec encode(iodata()) :: iodata()
  def encode(data) do
    n = IO.iodata_length(data)
    if n > @max_payload, do: raise(ArgumentError, "pkt-line payload over #{@max_payload} bytes")
    [hex4(n + 4), data]
  end

  @doc "A text pkt-line: `line` plus a newline."
  def line(line), do: encode([line, "\n"])

  @doc "`data` on side-band `band` (1 pack data, 2 progress, 3 fatal error), split into pkt-lines."
  @spec side_band(1..3, iodata()) :: iodata()
  def side_band(band, data), do: data |> IO.iodata_to_binary() |> bands(band, [])

  defp bands(<<>>, _band, acc), do: Enum.reverse(acc)

  defp bands(bin, band, acc) when byte_size(bin) <= @band_chunk,
    do: bands(<<>>, band, [encode([band, bin]) | acc])

  defp bands(bin, band, acc) do
    <<chunk::binary-size(@band_chunk), rest::binary>> = bin
    bands(rest, band, [encode([band, chunk]) | acc])
  end

  defp hex4(n), do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")

  @doc "The next packet of `bin`: `{pkt, rest}`, `:more` when `bin` ends inside one, or `{:error, reason}`."
  @spec next(binary()) :: {pkt(), binary()} | :more | {:error, String.t()}
  def next(<<"0000", rest::binary>>), do: {:flush, rest}
  def next(<<"0001", rest::binary>>), do: {:delim, rest}
  def next(<<"0002", rest::binary>>), do: {:response_end, rest}

  def next(<<len::binary-4, rest::binary>>) do
    case if(len =~ ~r/\A[0-9a-fA-F]{4}\z/, do: Integer.parse(len, 16), else: :error) do
      {n, ""} when n >= 4 and n <= @max_payload + 4 ->
        if byte_size(rest) >= n - 4 do
          len = n - 4
          <<data::binary-size(^len), rest::binary>> = rest
          {{:data, data}, rest}
        else
          :more
        end

      _ ->
        {:error, "bad pkt-line length"}
    end
  end

  def next(_short), do: :more

  @doc """
  Reads data packets up to the next flush or delim: `{:ok, lines, terminator, rest}` with each line's trailing
  newline removed. At most `max` lines (default 200,000).
  """
  @spec read_section(binary(), pos_integer()) ::
          {:ok, [binary()], :flush | :delim, binary()} | {:error, String.t()}
  def read_section(bin, max \\ 200_000), do: section(bin, max, [])

  defp section(_bin, 0, _acc), do: {:error, "too many pkt-lines"}

  defp section(bin, left, acc) do
    case next(bin) do
      {:flush, rest} -> {:ok, Enum.reverse(acc), :flush, rest}
      {:delim, rest} -> {:ok, Enum.reverse(acc), :delim, rest}
      {:response_end, _} -> {:error, "unexpected response-end"}
      {{:data, data}, rest} -> section(rest, left - 1, [chomp(data) | acc])
      :more -> {:error, "truncated pkt-line stream"}
      {:error, _} = e -> e
    end
  end

  defp chomp(data) do
    if String.ends_with?(data, "\n"), do: binary_part(data, 0, byte_size(data) - 1), else: data
  end
end
