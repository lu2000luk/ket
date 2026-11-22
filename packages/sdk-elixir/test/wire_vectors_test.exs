defmodule KetSdk.WireVectorsTest do
  # SDK_SPEC.md §5: every encode vector of packages/wire/vectors, byte for byte (read in place).
  use ExUnit.Case, async: true

  alias KetSdk.{TestJSON, Wire}

  @dir Path.expand("../../wire/vectors", __DIR__)
  @codecs [:none, :deflate_raw, :gzip, :zstd]
  @fields ~w(event ts uuid anonymous_id app_user_id session_id context consent properties set set_once unset groups)

  @vectors for p <- Path.wildcard(Path.join(@dir, "*.json")),
               File.read!(p) =~ ~r/"kind":\s*"encode"/,
               do: p

  test "all 14 encode vectors are found" do
    assert length(@vectors) == 14
  end

  for path <- @vectors do
    @path path
    test "encode vector #{Path.basename(path, ".json")}" do
      v = @path |> File.read!() |> TestJSON.ordered() |> Map.new()
      kpk = File.read!(String.replace_suffix(@path, ".json", ".kpk"))
      frame = Map.new(v["frame"])
      input = Map.new(v["input"])
      events = Enum.map(input["events"], &event/1)

      batch =
        %{events: events}
        |> put(:identity, input["identity"] && Enum.map(input["identity"], &identity/1))
        |> put(:sdk_stats, input["sdk_stats"])

      {body, _} = Wire.encode_body(batch)
      codec = Enum.at(@codecs, frame["codec"])
      data = binary_part(kpk, header_len(frame), byte_size(kpk) - header_len(frame))

      if codec != :none do
        assert decompress(data, codec) == body
        assert decompress(Wire.compress(body, codec), codec) == body
      end

      opts = [
        batch_id: frame["batch_id"],
        sent_at: frame["sent_at_ms"],
        event_count: length(events),
        codec: codec,
        data: if(codec != :none, do: data),
        crc: frame["crc"],
        retry: frame["retry"]
      ]

      assert Wire.encode_frame(body, opts) == kpk
    end
  end

  test "stamp sets sent_at and RETRY in place of the header only" do
    f = Wire.encode_frame("body", batch_id: Wire.uuidv7(1), sent_at: 1, event_count: 1)
    s = Wire.stamp(f, 0x0102030405, true)

    assert <<"KPK", 1, 0, 4, 1, 0, _::binary-16, 0x0102030405::little-64, 4::little-32, "body">> =
             s
  end

  test "derived uuids (SPEC.md §11)" do
    id = "019aa0f1-2c3d-7a11-9b22-334455667788"
    assert Wire.derive_uuid(1_795_168_800_000, id, 0) == "01a1f866-0d00-7a11-9b22-334455667788"
    assert Wire.derive_uuid(1_795_168_801_500, id, 1) == "01a1f866-12dc-7a11-9b22-334455667789"
  end

  test "crc32c check value" do
    assert Wire.crc32c("123456789") == 0xE3069283
  end

  defp event(kv) do
    # k is one of @fields, so the atom set is closed; to_existing_atom fails before Wire is loaded
    for {k, v} <- kv, k in @fields, into: %{}, do: {String.to_atom(k), v}
  end

  defp identity(kv), do: %{app_user_id: kv_get(kv, "app_user_id"), token: kv_get(kv, "token")}
  defp kv_get(kv, k), do: kv |> List.keyfind(k, 0) |> elem(1)
  defp put(m, _, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)
  defp header_len(frame), do: if(frame["crc"], do: 40, else: 36)

  defp decompress(d, :gzip), do: :zlib.gunzip(d)
  defp decompress(d, :zstd), do: d |> :zstd.decompress() |> IO.iodata_to_binary()

  defp decompress(d, :deflate_raw) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, -15)
    out = IO.iodata_to_binary(:zlib.inflate(z, d))
    :zlib.close(z)
    out
  end
end
