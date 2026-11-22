defmodule Ket.AI.AudioTest do
  # Container durations from headers only (04 §24.1): synthetic headers per container.
  use ExUnit.Case, async: true

  alias Ket.AI.Audio

  defp wav(rate, data),
    do:
      <<"RIFF", byte_size(data) + 36::32-little, "WAVEfmt ", 16::32-little, 1::16-little,
        1::16-little, rate::32-little, rate::32-little, 1::16-little, 8::16-little, "data",
        byte_size(data)::32-little, data::binary>>

  # MPEG-1 Layer III, 128 kbit/s, 44.1 kHz, stereo
  @frame <<0xFF, 0xFB, 0x90, 0x00>>

  test "WAV from fmt and data chunks, also when the data size is streamed (0xFFFFFFFF)" do
    assert Audio.detect(wav(8000, "ab")) == :wav
    assert Audio.duration(wav(8000, :binary.copy(<<0>>, 4000))) == 0.5

    <<head::binary-40, _size::32, data::binary>> = wav(8000, :binary.copy(<<0>>, 2000))
    assert Audio.duration(head <> <<0xFFFFFFFF::32>> <> data) == 0.25
  end

  test "MP3 CBR from the first frame's bitrate, after an ID3v2 tag" do
    cbr = @frame <> :binary.copy(<<0>>, 15_996)
    assert Audio.detect(cbr) == :mp3
    assert Audio.duration(cbr) == 1.0

    id3 = <<"ID3", 3, 0, 0, 0, 0, 0, 10>> <> :binary.copy(<<1>>, 10)
    assert Audio.detect(id3 <> cbr) == :mp3
    assert Audio.duration(id3 <> cbr) == 1.0
  end

  test "MP3 VBR from the Xing frame count" do
    xing =
      @frame <>
        :binary.copy(<<0>>, 32) <> "Xing" <> <<1::32, 100::32>> <> :binary.copy(<<0>>, 500)

    assert Audio.duration(xing) == 2.612
  end

  test "Ogg Opus from the last granule position less the pre-skip" do
    page = fn type, granule, payload ->
      <<"OggS", 0, type, granule::64-little, 1::32, 0::32, 0::32, 1, byte_size(payload)>> <>
        payload
    end

    head = page.(2, 0, <<"OpusHead", 1, 2, 312::16-little, 48_000::32-little, 0::16, 0>>)
    ogg = head <> page.(0, 24_000, "x") <> page.(4, 48_312, "y")
    assert Audio.detect(ogg) == :ogg
    assert Audio.duration(ogg) == 1.0
  end

  test "FLAC from STREAMINFO" do
    info =
      <<4096::16, 4096::16, 0::24, 0::24, 44_100::20, 1::3, 15::5, 88_200::36>> <>
        :binary.copy(<<0>>, 16)

    flac = "fLaC" <> <<0x80, 0, 0, 34>> <> info
    assert Audio.duration(flac) == 2.0
  end

  test "MP4/M4A from moov/mvhd, past other boxes" do
    mvhd = <<0, 0::24, 0::32, 0::32, 1000::32, 3500::32>> <> :binary.copy(<<0>>, 80)
    moov_body = <<byte_size(mvhd) + 8::32, "mvhd">> <> mvhd

    m4a =
      <<16::32, "ftypM4A ", 0::32>> <>
        <<16::32, "free", 0::64>> <> <<byte_size(moov_body) + 8::32, "moov">> <> moov_body

    assert Audio.detect(m4a) == :m4a
    assert Audio.duration(m4a) == 3.5
  end

  test "WebM from Info Duration × TimecodeScale" do
    webm =
      <<0x1A, 0x45, 0xDF, 0xA3, 0x80>> <>
        <<0x2A, 0xD7, 0xB1, 0x83, 1_000_000::24>> <> <<0x44, 0x89, 0x88, 4500.0::float-64>>

    assert Audio.detect(webm) == :webm
    assert Audio.duration(webm) == 4.5
  end

  test "unknown or lying headers give nil; speech estimates use the format's nominal rate" do
    assert Audio.detect("hello") == nil
    assert Audio.duration("hello") == nil
    assert Audio.duration(<<"RIFF", 0::32, "WAVE", "fmt ", 99::32-little>>) == nil
    assert Audio.estimate_seconds("pcm", 48_000) == 1.0
    assert Audio.estimate_seconds(nil, 16_000) == 1.0
  end

  test "min_seconds: a WAV whose byte_rate claims ~0 s still holds its bytes at the highest plausible rate" do
    data = :binary.copy(<<0>>, 288_000)
    lying = wav(0xFFFFFFFF, data)
    assert Audio.duration(lying) < 0.001
    assert Audio.min_seconds(lying) >= 1.0

    assert Audio.min_seconds(wav(8_000, :binary.copy(<<0>>, 8_000))) <
             Audio.duration(wav(8_000, :binary.copy(<<0>>, 8_000)))
  end
end
