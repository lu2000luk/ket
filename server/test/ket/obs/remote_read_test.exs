defmodule Ket.Obs.RemoteReadTest do
  # #405 (21 §5.3.4): remote read's wire formats round-trip as a Prometheus client decodes them: snappy blocks,
  # the ReadRequest, SAMPLES responses, STREAMED_XOR_CHUNKS frames (CRC32C) and Gorilla XOR chunks.
  use ExUnit.Case, async: true

  alias Ket.Obs.RemoteRead

  test "snappy round-trips, and copies decode" do
    for bin <- ["", "a", String.duplicate("ab", 40_000), :crypto.strong_rand_bytes(70_000)] do
      assert {:ok, ^bin} = bin |> RemoteRead.snappy_encode() |> RemoteRead.snappy_decode()
    end

    # "abcabcabcabc": literal "abc" then a 1-byte-offset copy of 9 bytes (overlapping)
    assert {:ok, "abcabcabcabc"} = RemoteRead.snappy_decode(<<12, 8, "abc", 0::3, 5::3, 1::2, 3>>)
    # a 2-byte-offset copy
    assert {:ok, "xyxy"} = RemoteRead.snappy_decode(<<4, 4, "xy", 1::6, 2::2, 2::little-16>>)
    assert {:error, _} = RemoteRead.snappy_decode(<<5, 0, "a">>)
    assert {:error, _} = RemoteRead.snappy_decode(<<4, 0::3, 0::3, 1::2, 9>>)
    assert {:error, _} = RemoteRead.snappy_decode(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>)
  end

  test "crc32c is Castagnoli" do
    assert RemoteRead.crc32c("123456789") == 0xE3069283
    assert RemoteRead.crc32c("") == 0
  end

  test "XOR chunks round-trip every timestamp and value shape" do
    samples = [
      {1_700_000_000_000, 1.0},
      {1_700_000_015_000, 1.0},
      {1_700_000_030_000, 2.5},
      {1_700_000_045_001, -3.0e10},
      {1_700_000_060_000, :nan},
      {1_700_000_075_000, :inf},
      {1_700_000_075_001, :ninf},
      {1_700_001_075_001, 0.0},
      {1_700_101_075_001, 123_456.789},
      {1_800_000_000_000, 5.0e-324},
      {1_800_000_000_001, 5.0e-324}
    ]

    assert samples |> RemoteRead.xor_chunk() |> RemoteRead.decode_xor() == samples
    assert [] |> RemoteRead.xor_chunk() |> RemoteRead.decode_xor() == []
    assert [{-5, 1.0}] |> RemoteRead.xor_chunk() |> RemoteRead.decode_xor() == [{-5, 1.0}]

    # every delta-of-delta width, both signs, and each range's bound
    ts =
      Enum.scan(
        [0, 1000, 1000, 9192, 1000, -7191, 66_536, 1000, 525_288, 1000, 10_000_000, 1000],
        &(&1 + &2)
      )

    s = Enum.map(ts, &{&1, &1 / 7})
    assert s |> RemoteRead.xor_chunk() |> RemoteRead.decode_xor() == s
  end

  test "a ReadRequest round-trips" do
    queries = [
      %{start_ms: 1000, end_ms: 2000, matchers: [{"__name__", "=", "up"}, {"job", "=~", "a|b"}]},
      %{start_ms: -1, end_ms: 0, matchers: [{"x", "!=", ""}, {"y", "!~", ".*"}]}
    ]

    body = RemoteRead.encode_request(queries, [RemoteRead.streamed(), RemoteRead.samples()])
    assert {:ok, %{queries: ^queries, accepted: [1, 0]}} = RemoteRead.decode_request(body)

    assert {:ok, %{queries: [], accepted: []}} =
             RemoteRead.decode_request(RemoteRead.snappy_encode(""))

    assert {:error, _} = RemoteRead.decode_request(RemoteRead.snappy_encode(<<0x0A, 0x05, 1>>))
    assert {:error, _} = RemoteRead.decode_request("not snappy")
  end

  defp results do
    long = for i <- 0..299, do: {1_000_000 + i * 15_000, i * 1.0}

    [
      [
        %{labels: [{"__name__", "up"}, {"job", "a"}], samples: [{1000, 1.0}, {2000, :nan}]},
        %{labels: [{"__name__", "up"}, {"job", "b"}], samples: long}
      ],
      [],
      [%{labels: [{"__name__", "x"}], samples: [{-5, :inf}]}]
    ]
  end

  test "a SAMPLES response decodes" do
    assert {:ok, decoded} =
             results() |> RemoteRead.read_response() |> RemoteRead.decode_read_response()

    assert decoded == results()
  end

  test "a STREAMED_XOR_CHUNKS stream decodes, ≤ 120 samples a chunk, CRCs checked" do
    bin = results() |> RemoteRead.frames() |> IO.iodata_to_binary()
    assert {:ok, frames} = RemoteRead.decode_frames(bin)
    assert Enum.map(frames, & &1.query_index) == [0, 0, 2]

    [a, b, x] = Enum.map(frames, fn %{series: [s]} -> s end)
    assert a.labels == [{"__name__", "up"}, {"job", "a"}]

    assert [
             %{
               type: 1,
               min_time_ms: 1000,
               max_time_ms: 2000,
               samples: [{1000, 1.0}, {2000, :nan}]
             }
           ] = a.chunks

    assert Enum.map(b.chunks, &length(&1.samples)) == [120, 120, 60]

    assert Enum.flat_map(b.chunks, & &1.samples) ==
             Enum.at(results(), 0) |> Enum.at(1) |> Map.get(:samples)

    assert [%{samples: [{-5, :inf}]}] = x.chunks

    <<size, crc::32, body::binary>> = bin

    assert {:error, "frame checksum mismatch"} =
             RemoteRead.decode_frames(<<size, crc + 1::32, body::binary>>)

    assert {:error, _} = RemoteRead.decode_frames(binary_part(bin, 0, 10))
  end
end
