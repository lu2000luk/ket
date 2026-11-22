defmodule Ket.AI.Audio do
  @moduledoc """
  Audio container facts for the TTS and STT kinds (04 §24.1, §24.5, §24.6), read from headers only: no decoding and
  no ffmpeg (04 §24 Decided).

    * `detect/1`: the container from its magic bytes (`:wav`, `:mp3`, `:ogg`, `:flac`, `:m4a` (any MP4/ISO-BMFF),
      `:webm` (Matroska too)), nil when unknown.
    * `duration/1`: seconds (rounded to the millisecond) from the container header: WAV `fmt `/`data` chunks, MP3
      Xing/Info or VBRI frame counts else the first frame's bitrate (CBR), the last Ogg page's granule position
      (Opus at 48 kHz less its pre-skip, Vorbis at its own rate), FLAC STREAMINFO, MP4 `moov/mvhd`, Matroska
      `Info/Duration` × `TimecodeScale`. nil when the header does not say.
    * `estimate_seconds/2`: generated speech seconds from a byte count and the response format's nominal rate
      (TTS output, flagged estimated by the caller).
  """

  @type container :: :wav | :mp3 | :ogg | :flac | :m4a | :webm

  @doc "The container of `bin` from its magic bytes, or nil."
  @spec detect(binary()) :: container() | nil
  def detect(<<"RIFF", _::32, "WAVE", _::binary>>), do: :wav
  def detect(<<"OggS", _::binary>>), do: :ogg
  def detect(<<"fLaC", _::binary>>), do: :flac
  def detect(<<_::32, "ftyp", _::binary>>), do: :m4a
  def detect(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: :webm
  def detect(<<"ID3", _::binary>>), do: :mp3
  def detect(<<0xFF, b, _::binary>>) when Bitwise.band(b, 0xE0) == 0xE0, do: :mp3
  def detect(_), do: nil

  @doc "The MIME type of a container (for uploads without one)."
  @spec mime(container() | nil) :: String.t()
  def mime(:wav), do: "audio/wav"
  def mime(:mp3), do: "audio/mpeg"
  def mime(:ogg), do: "audio/ogg"
  def mime(:flac), do: "audio/flac"
  def mime(:m4a), do: "audio/mp4"
  def mime(:webm), do: "audio/webm"
  def mime(_), do: "application/octet-stream"

  @doc "The file extension of a container (`format` of OpenRouter's `input_audio`)."
  @spec ext(container() | nil) :: String.t() | nil
  def ext(nil), do: nil
  def ext(c), do: Atom.to_string(c)

  @doc "Seconds of audio in `bin` from its container header, or nil."
  @spec duration(binary()) :: float() | nil
  def duration(bin) when is_binary(bin) do
    s = seconds(detect(bin), bin)
    if is_number(s) and s >= 0, do: Float.round(s / 1, 3)
  rescue
    # a header that lies about its own sizes; the caller falls back to no measurement
    _ -> nil
  end

  defp seconds(:wav, bin), do: wav(bin)
  defp seconds(:mp3, bin), do: mp3(bin)
  defp seconds(:ogg, bin), do: ogg(bin)
  defp seconds(:flac, bin), do: flac(bin)
  defp seconds(:m4a, bin), do: mp4(bin)
  defp seconds(:webm, bin), do: webm(bin)
  defp seconds(nil, _bin), do: nil

  @doc """
  Seconds to bill for an uploaded `bin`: the header's duration, but never less than the size at a generous
  bitrate ceiling (96 kHz 24-bit stereo for WAV/FLAC, 320 kbps otherwise), so a header that lies short or an
  unrecognised container does not bill about 0.
  """
  @spec billable_seconds(binary()) :: float()
  def billable_seconds(bin) when is_binary(bin) do
    ceiling = if detect(bin) in [:wav, :flac], do: 576_000, else: 40_000
    max(duration(bin) || 0.0, Float.round(byte_size(bin) / ceiling, 3))
  end

  # nominal bytes per second of the TTS response formats (04 §24.5): OpenAI's pcm/wav are 24 kHz 16-bit mono, the
  # compressed ones are typical bitrates
  @rates %{
    "pcm" => 48_000,
    "wav" => 48_000,
    "mp3" => 16_000,
    "aac" => 8_000,
    "opus" => 4_000,
    "flac" => 24_000
  }

  # the highest plausible bytes per second per container (48 kHz 24-bit stereo PCM, 320 kbit/s MP3/AAC, 510 kbit/s
  # Opus): a header claiming fewer seconds than `bytes / rate` lies
  @max_rates %{wav: 288_000, flac: 288_000, mp3: 40_000, m4a: 40_000, ogg: 64_000, webm: 64_000}

  @doc """
  The fewest seconds `bin` can hold (its size at the container's highest plausible bitrate): the floor of an
  uploaded file's billed duration, since its header is written by the caller.
  """
  @spec min_seconds(binary()) :: float()
  def min_seconds(bin) when is_binary(bin),
    do: Float.round(byte_size(bin) / Map.get(@max_rates, detect(bin), 288_000), 3)

  @doc "Estimated seconds of `bytes` of generated speech in `format` (`mp3` when unknown)."
  @spec estimate_seconds(String.t() | nil, non_neg_integer()) :: float()
  def estimate_seconds(format, bytes),
    do: Float.round(bytes / Map.get(@rates, format, @rates["mp3"]), 3)

  # --- WAV ------------------------------------------------------------------------------------------------------

  defp wav(<<"RIFF", _::32, "WAVE", rest::binary>>), do: wav_chunks(rest, nil)

  defp wav_chunks(<<"fmt ", size::32-little, data::binary-size(size), rest::binary>>, _rate) do
    <<_tag::16-little, _ch::16-little, _sr::32-little, byte_rate::32-little, _::binary>> = data
    wav_chunks(pad(rest, size), byte_rate)
  end

  defp wav_chunks(<<"data", size::32-little, rest::binary>>, rate)
       when is_integer(rate) and rate > 0 do
    # a streamed WAV says 0 or 0xFFFFFFFF; a truncated one says more than it has
    n = if size in [0, 0xFFFFFFFF] or size > byte_size(rest), do: byte_size(rest), else: size
    n / rate
  end

  defp wav_chunks(<<_id::binary-4, size::32-little, rest::binary>>, rate)
       when size <= byte_size(rest),
       do: wav_chunks(rest |> binary_part(size, byte_size(rest) - size) |> pad(size), rate)

  defp wav_chunks(_, _), do: nil

  defp pad(<<_, rest::binary>>, size) when rem(size, 2) == 1, do: rest
  defp pad(rest, _), do: rest

  # --- MP3 ------------------------------------------------------------------------------------------------------

  @l3_v1 {0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320}
  @l3_v2 {0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}

  defp mp3(bin) do
    start = id3_end(bin)

    case frame_at(bin, start, min(byte_size(bin), start + 65_536)) do
      {at, h} -> xing(bin, at, h) || vbri(bin, at, h) || cbr(bin, at, h)
      nil -> nil
    end
  end

  defp id3_end(<<"ID3", _maj, _min, flags, s1, s2, s3, s4, _::binary>>) do
    import Bitwise
    size = (s1 <<< 21) + (s2 <<< 14) + (s3 <<< 7) + s4
    10 + size + if(band(flags, 0x10) != 0, do: 10, else: 0)
  end

  defp id3_end(_), do: 0

  defp frame_at(bin, i, limit) when i + 4 <= limit do
    case header(binary_part(bin, i, 4)) do
      nil -> frame_at(bin, i + 1, limit)
      h -> {i, h}
    end
  end

  defp frame_at(_bin, _i, _limit), do: nil

  # MPEG audio Layer III frame header
  defp header(
         <<0x7FF::11, ver::2, 1::2, _prot::1, br::4, sr::2, _pad::1, _priv::1, mode::2, _::6>>
       )
       when ver != 1 and br not in [0, 15] and sr != 3 do
    v1 = ver == 3
    rates = if v1, do: {44_100, 48_000, 32_000}, else: {22_050, 24_000, 16_000}
    rate = elem(rates, sr) |> div(if ver == 0, do: 2, else: 1)

    %{
      bitrate: elem(if(v1, do: @l3_v1, else: @l3_v2), br) * 1000,
      rate: rate,
      spf: if(v1, do: 1152, else: 576),
      side: side_info(v1, mode == 3)
    }
  end

  defp header(_), do: nil

  defp side_info(true, true), do: 17
  defp side_info(true, false), do: 32
  defp side_info(false, true), do: 9
  defp side_info(false, false), do: 17

  defp xing(bin, at, h) do
    off = at + 4 + h.side

    case bin do
      <<_::binary-size(^off), tag::binary-4, flags::32, frames::32, _::binary>>
      when tag in ["Xing", "Info"] and rem(flags, 2) == 1 and frames > 0 ->
        frames * h.spf / h.rate

      _ ->
        nil
    end
  end

  defp vbri(bin, at, h) do
    off = at + 36

    case bin do
      <<_::binary-size(^off), "VBRI", _v::16, _d::16, _q::16, _bytes::32, frames::32, _::binary>>
      when frames > 0 ->
        frames * h.spf / h.rate

      _ ->
        nil
    end
  end

  defp cbr(bin, at, h), do: (byte_size(bin) - at) * 8 / h.bitrate

  # --- Ogg (Opus, Vorbis) ---------------------------------------------------------------------------------------

  defp ogg(<<"OggS", _::binary-22, nseg, _segs::binary-size(nseg), rest::binary>> = bin) do
    {rate, preskip} =
      case rest do
        <<"OpusHead", _ver, _ch, pre::16-little, _::binary>> -> {48_000, pre}
        <<1, "vorbis", _ver::32, _ch, sr::32-little, _::binary>> -> {sr, 0}
        _ -> {nil, 0}
      end

    with r when is_integer(r) and r > 0 <- rate,
         g when is_integer(g) <- last_granule(bin) do
      max(g - preskip, 0) / r
    else
      _ -> nil
    end
  end

  defp ogg(_), do: nil

  # only the tail: an Ogg page is at most 65_307 bytes, and matching the whole upload would allocate per "OggS"
  defp last_granule(bin) do
    from = max(byte_size(bin) - 65_334, 0)
    bin = binary_part(bin, from, byte_size(bin) - from)

    bin
    |> :binary.matches("OggS")
    |> Enum.reverse()
    |> Enum.find_value(fn {at, _} ->
      case bin do
        <<_::binary-size(^at), "OggS", 0, _type, g::64-little, _::binary>>
        when g != 0xFFFFFFFFFFFFFFFF ->
          g

        _ ->
          nil
      end
    end)
  end

  # --- FLAC -----------------------------------------------------------------------------------------------------

  defp flac(
         <<"fLaC", _blk::32, _min::16, _max::16, _minf::24, _maxf::24, rate::20, _ch::3, _bps::5,
           total::36, _::bitstring>>
       )
       when rate > 0,
       do: total / rate

  defp flac(_), do: nil

  # --- MP4 / M4A ------------------------------------------------------------------------------------------------

  defp mp4(bin) do
    with {:ok, moov} <- box(bin, "moov"),
         {:ok, mvhd} <- box(moov, "mvhd") do
      case mvhd do
        <<0, _f::24, _c::32, _m::32, scale::32, d::32, _::binary>> when scale > 0 -> d / scale
        <<1, _f::24, _c::64, _m::64, scale::32, d::64, _::binary>> when scale > 0 -> d / scale
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  # the payload of the first box `type` among the boxes of `bin`
  defp box(<<size::32, type::binary-4, rest::binary>>, want) do
    {head, len} =
      case {size, rest} do
        {1, <<big::64, _::binary>>} -> {16, big}
        {0, _} -> {8, byte_size(rest) + 8}
        _ -> {8, size}
      end

    payload_len = len - head
    payload_at = head - 8

    cond do
      len < head or (payload_at + payload_len > byte_size(rest) and type != want) ->
        :error

      type == want ->
        {:ok, binary_part(rest, payload_at, min(payload_len, byte_size(rest) - payload_at))}

      true ->
        box(
          binary_part(rest, payload_at + payload_len, byte_size(rest) - payload_at - payload_len),
          want
        )
    end
  end

  defp box(_, _), do: :error

  # --- WebM / Matroska ------------------------------------------------------------------------------------------

  # shortcut: searches the first MiB for the Info element IDs instead of walking EBML; Info precedes the clusters in
  # muxer output, upgrade to a real EBML walk if a muxer puts Info late
  defp webm(bin) do
    head = binary_part(bin, 0, min(byte_size(bin), 1_048_576))

    scale =
      case :binary.match(head, <<0x2A, 0xD7, 0xB1>>) do
        {at, 3} -> ebml_uint(binary_part(head, at + 3, byte_size(head) - at - 3))
        :nomatch -> nil
      end || 1_000_000

    case webm_duration(head) do
      nil -> nil
      d -> d * scale / 1_000_000_000
    end
  end

  defp webm_duration(head) do
    case :binary.match(head, [<<0x44, 0x89, 0x88>>, <<0x44, 0x89, 0x84>>]) do
      {at, 3} ->
        case binary_part(head, at + 2, byte_size(head) - at - 2) do
          <<0x88, f::float-64, _::binary>> -> f
          <<0x84, f::float-32, _::binary>> -> f
          _ -> nil
        end

      :nomatch ->
        nil
    end
  end

  # an EBML unsigned integer with a one-byte size (0x81..0x88)
  defp ebml_uint(<<1::1, 0::3, n::4, rest::binary>>) when n in 1..8 do
    bits = n * 8
    <<v::size(^bits), _::binary>> = rest
    v
  end

  defp ebml_uint(_), do: nil
end
