defmodule Ket.WireTest do
  use ExUnit.Case, async: true

  alias Ket.Fixtures.KPK
  alias Ket.Wire
  alias Ket.Wire.{Batch, Native}

  defp hex(s), do: s |> String.replace(~r/\s/, "") |> Base.decode16!(case: :lower)

  # 02 §4.11, byte for byte.
  defp worked_example do
    strings =
      ~w($pageview $current_url https://ket.dev/pricing anon_7f3a signup_clicked plan pro seats $os macOS $lib web)
      |> Enum.map_join(&<<byte_size(&1), &1::binary>>)

    hex("4b504b 01 00 00 0200 019aa0f12c3d7a119b22334455667788 822166f8a1010000 bb000000") <>
      hex("000d66f8a1010000 016b0c") <>
      strings <>
      hex("""
      0211 01 019aa0f12c3d7e4f8a5b6c7d8e9fa0b1
      0308 01 02 08 05 09 0a 05 0b
      0409 02 00 01 01 05 04 01 05 05
      051c 02 00 00 00 04 00 01 01 0140 01 02 02 01 dc0b 04 00 01 01 0140 01 06 01 07 03 06
      """)
  end

  test "decodes the plan's worked example" do
    session = hex("019aa0f12c3d7e4f8a5b6c7d8e9fa0b1")

    assert {:ok, %Batch{events: [e0, e1]} = batch} = Wire.decode(worked_example())

    assert {batch.base_ts, batch.sent_at, batch.warnings} ==
             {1_795_168_800_000, 1_795_168_805_250, []}

    assert Enum.map(batch.contexts, &:json.decode/1) == [%{"$os" => "macOS", "$lib" => "web"}]

    assert {"$pageview", 1_795_168_800_000, "anon_7f3a", nil, ^session, 0, 0x4001, uuid0, props0,
            nil, nil, [], []} = e0

    assert KPK.uuid_string(uuid0) == "01a1f866-0d00-7a11-9b22-334455667788"

    assert :json.decode(props0) ==
             %{"$current_url" => "https://ket.dev/pricing", "$os" => "macOS", "$lib" => "web"}

    assert {"signup_clicked", 1_795_168_801_500, "anon_7f3a", nil, ^session, 0, 0x4001, uuid1,
            props1, nil, nil, [], []} = e1

    assert KPK.uuid_string(uuid1) == "01a1f866-12dc-7a11-9b22-334455667789"

    assert :json.decode(props1) ==
             %{"plan" => "pro", "seats" => 3, "$os" => "macOS", "$lib" => "web"}
  end

  for codec <- [:none, :deflate, :gzip, :zstd] do
    test "round-trips the web fixture with codec #{codec}" do
      events = KPK.web_events(50)
      assert {:ok, batch} = Wire.decode(KPK.frame(events, codec: unquote(codec)))
      assert_decoded(events, batch)
    end
  end

  test "round-trips every value type and optional field" do
    at = DateTime.from_unix!(1_795_168_800_123, :millisecond)
    id = :crypto.strong_rand_bytes(16)

    event = %{
      event: "everything",
      ts: 1_795_168_800_000,
      app_user_id: "user \"quoted\"\n",
      uuid: id,
      consent: 0x8000,
      properties: %{
        "int" => -9_007_199_254_740_993,
        "float" => 0.1,
        "bool" => false,
        "str" => "tab\there",
        "long" => String.duplicate("é", 200),
        "list" => [1, "two", [3.5, nil], %{"k" => true}],
        "obj" => %{"nested" => %{"deep" => [at]}},
        "at" => at,
        "uuid" => {:uuid, id},
        "nothing" => nil
      },
      set: %{"plan" => "team"},
      set_once: %{"first" => at},
      unset: ["old", "older"],
      groups: [{"company", "acme"}, {"team", "core"}]
    }

    assert {:ok, %Batch{events: [e], warnings: []} = batch} = Wire.decode(KPK.frame([event]))
    assert_decoded([event], batch)
    assert {_, _, nil, "user \"quoted\"\n", nil, nil, 0x8000, ^id, _, _, _, _, _} = e
  end

  test "batches over the normal-scheduler limits decode on a dirty scheduler with the same result" do
    refute Wire.dirty?(200, 256 * 1024)
    assert Wire.dirty?(201, 100)
    assert Wire.dirty?(1, 256 * 1024 + 1)

    events = KPK.max_size_events()
    body = KPK.body(events)
    assert byte_size(body) in (4 * 1024 * 1024 - 200_000)..(4 * 1024 * 1024)

    count = length(events)

    assert Native.decode(body, KPK.batch_id(), nil, count) ==
             Native.decode_dirty(body, KPK.batch_id(), nil, count)

    assert {:ok, batch} = Wire.decode(KPK.frame(events, codec: :zstd))
    assert_decoded(events, batch)
  end

  describe "rejects" do
    setup do
      %{body: KPK.body(KPK.web_events(3))}
    end

    test "bad headers", %{body: body} do
      frame = KPK.header(byte_size(body), count: 3) <> body
      <<pre::binary-3, _version, rest::binary>> = frame
      assert Wire.decode(pre <> <<2>> <> rest) == {:error, :unsupported_wire_version}

      for {offset, byte, error} <- [
            {4, 4, :unsupported_codec},
            {5, 0x01, :unsupported_dict},
            {5, 0x02, :invalid_frame},
            {5, 0x08, :invalid_frame}
          ] do
        <<pre::binary-size(^offset), _, rest::binary>> = frame
        assert Wire.decode(pre <> <<byte>> <> rest) == {:error, error}
      end

      assert Wire.decode(KPK.header(byte_size(body), count: 0) <> body) ==
               {:error, :invalid_frame}

      assert Wire.decode(KPK.header(byte_size(body), count: 1001) <> body) ==
               {:error, :batch_too_large}

      assert Wire.decode(KPK.header(4 * 1024 * 1024 + 1, count: 3) <> body) ==
               {:error, :body_too_large}

      assert Wire.decode(binary_part(frame, 0, 20)) == {:error, :invalid_frame}
      assert Wire.decode("not a frame") == {:error, :invalid_frame}
    end

    test "a body that does not match the header", %{body: body} do
      assert Wire.decode(KPK.header(byte_size(body) + 1, count: 3) <> body) ==
               {:error, :invalid_frame}

      assert Wire.decode(KPK.header(byte_size(body), count: 2) <> body) ==
               {:error, :invalid_frame}

      for codec <- [:deflate, :gzip, :zstd] do
        frame = KPK.frame(KPK.web_events(3), codec: codec)
        truncated = binary_part(frame, 0, byte_size(frame) - 4)
        assert Wire.decode(truncated) == {:error, :invalid_frame}, "#{codec} truncated"
      end
    end

    test "decompression bombs" do
      bomb = :binary.copy(<<0>>, 5 * 1024 * 1024)

      for {codec, data} <- [
            deflate: :zlib.zip(bomb),
            gzip: :zlib.gzip(bomb),
            zstd: IO.iodata_to_binary(:zstd.compress(bomb))
          ] do
        assert Wire.decode(KPK.header(1000, count: 1, codec: codec) <> data) ==
                 {:error, :invalid_frame},
               "#{codec}"
      end
    end

    # SPEC §3: the compressed stream ends exactly at the end of the data and yields body_len bytes.
    test "compressed streams with a tail, more members or a short output" do
      events = KPK.web_events(3)
      body = KPK.body(events)
      {first, second} = :erlang.split_binary(body, 40)
      zstd = fn b -> IO.iodata_to_binary(:zstd.compress(b)) end
      empty = %{deflate: :zlib.zip(""), gzip: :zlib.gzip(""), zstd: zstd.("")}

      streams = %{
        deflate: {:zlib.zip(body), :zlib.zip(first) <> :zlib.zip(second)},
        gzip: {:zlib.gzip(body), :zlib.gzip(first) <> :zlib.gzip(second)},
        zstd: {zstd.(body), zstd.(first) <> zstd.(second)}
      }

      for {codec, {stream, halves}} <- streams do
        frame = fn data, len -> KPK.header(len, count: 3, codec: codec) <> data end
        size = byte_size(body)
        assert {:ok, _} = Wire.decode(frame.(stream, size)), "#{codec} clean"

        for {name, data} <- [
              garbage: stream <> "x",
              garbage8: stream <> "garbage!",
              zero_byte: stream <> <<0>>,
              second_member: halves,
              empty_member: stream <> empty[codec]
            ] do
          assert Wire.decode(frame.(data, size)) == {:error, :invalid_frame}, "#{codec} #{name}"
        end

        assert Wire.decode(frame.(stream, size + 1)) == {:error, :invalid_frame}, "#{codec} short"
        assert Wire.decode(frame.(stream, size - 1)) == {:error, :invalid_frame}, "#{codec} long"
      end
    end

    # Output that is an exact multiple of zlib's 16 KiB chunk can look like a stream with a tail.
    test "a clean stream whose body is one zlib chunk" do
      base = KPK.body(KPK.web_events(3))
      pad = 16_384 - byte_size(base) - 3
      body = base <> <<0x90>> <> KPK.uvarint(pad) <> :binary.copy(<<0>>, pad)
      assert byte_size(body) == 16_384

      for {codec, data} <- [deflate: :zlib.zip(body), gzip: :zlib.gzip(body)] do
        assert {:ok, _} = Wire.decode(KPK.header(16_384, count: 3, codec: codec) <> data)
      end
    end

    # 02 §4.14: the normal scheduler's 8 x budget is not the limit, 64 x is.
    test "a batch past the small budget decodes on a dirty scheduler" do
      section = fn type, payload -> [type, KPK.uvarint(IO.iodata_length(payload)), payload] end
      lp = fn s -> [KPK.uvarint(byte_size(s)), s] end
      big = :binary.copy("x", 1000)

      event = [
        <<1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 1, 0x07>>,
        KPK.uvarint(30),
        :binary.copy(<<0x05, 3>>, 30)
      ]

      body =
        IO.iodata_to_binary([
          <<1000::little-64>>,
          section.(0x01, [4, lp.("ev"), lp.("k"), lp.("a"), lp.(big)]),
          section.(0x04, <<1, 0, 1, 1, 0xFF>>),
          section.(0x05, event)
        ])

      refute Wire.dirty?(1, byte_size(body))
      assert {:error, :output_budget} = Native.decode(body, KPK.batch_id(), nil, 1)

      assert {:ok, %Batch{events: [_]}} =
               Wire.decode(KPK.header(byte_size(body), count: 1) <> body)
    end

    test "decoder errors from the NIF", %{body: body} do
      bad = body <> <<0x06, 0>>

      assert Wire.decode(KPK.header(byte_size(bad), count: 3) <> bad) ==
               {:error, :unsupported_section}
    end

    # 02 §4.14: 102 KB that once expanded to 100 MB of properties_json on the normal scheduler.
    test "a body whose string refs expand past the output budget" do
      section = fn type, payload -> [type, KPK.uvarint(IO.iodata_length(payload)), payload] end
      lp = fn s -> [KPK.uvarint(byte_size(s)), s] end
      big = :binary.copy("x", 100_000)
      # ev {k: any}; one event, anon "a", k = [1000 × ref(big)]
      event = [
        <<1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 1, 0x07>>,
        KPK.uvarint(1000),
        :binary.copy(<<0x05, 3>>, 1000)
      ]

      body =
        IO.iodata_to_binary([
          <<1000::little-64>>,
          section.(0x01, [4, lp.("ev"), lp.("k"), lp.("a"), lp.(big)]),
          section.(0x04, <<1, 0, 1, 1, 0xFF>>),
          section.(0x05, event)
        ])

      refute Wire.dirty?(1, byte_size(body))

      assert Wire.decode(KPK.header(byte_size(body), count: 1) <> body) ==
               {:error, :invalid_frame}
    end
  end

  # packages/wire/vectors (SDK_SPEC.md §5): the NIF must produce every vector's `expected`.
  describe "golden vectors" do
    dir = Path.expand("../../../packages/wire/vectors", __DIR__)
    files = dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()
    test "exist", do: assert(length(unquote(files)) > 40)

    for file <- files do
      path = Path.join(dir, file)
      @external_resource path

      test file do
        v = :json.decode(File.read!(unquote(path)))
        kpk = File.read!(String.replace_suffix(unquote(path), ".json", ".kpk"))

        case v do
          %{"kind" => "reject", "error" => error} ->
            assert Wire.decode(kpk) == {:error, String.to_existing_atom(error)}

          %{"expected" => expected} ->
            assert {:ok, batch} = Wire.decode(kpk)
            assert vector_json(batch) == expected
        end
      end
    end
  end

  # A decoded batch in the shape of a vector's `expected` (nil as :json.decode's :null).
  defp vector_json(%Batch{} = b) do
    null = fn v -> if v == nil, do: :null, else: v end
    json = fn j -> if j, do: :json.decode(j), else: :null end

    %{
      "batch_id" => KPK.uuid_string(b.batch_id),
      "sent_at_ms" => b.sent_at,
      "retry" => b.retry,
      "base_ts" => b.base_ts,
      "contexts" => Enum.map(b.contexts, &:json.decode/1),
      "events" =>
        for {name, ts, anon, app_user, session, ctx, consent, uuid, props, set, set_once, unset,
             groups} <- b.events do
          %{
            "event" => name,
            "ts" => ts,
            "uuid" => KPK.uuid_string(uuid),
            "anonymous_id" => null.(anon),
            "app_user_id" => null.(app_user),
            "session_id" => if(session, do: KPK.uuid_string(session), else: :null),
            "context" => null.(ctx),
            "consent" => consent,
            "properties" => :json.decode(props),
            "set" => json.(set),
            "set_once" => json.(set_once),
            "unset" => unset,
            "groups" => Enum.map(groups, &Tuple.to_list/1)
          }
        end,
      "identity" => for({u, t} <- b.identity, do: %{"app_user_id" => u, "token" => t}),
      "sdk_stats" => null.(b.sdk_stats),
      "warnings" => Map.new(b.warnings, fn {k, n} -> {Atom.to_string(k), n} end)
    }
  end

  defp assert_uuid(e, uuid) do
    if e[:uuid],
      do: assert(uuid == e.uuid),
      else: assert(<<_::48, 7::4, _::12, 2::2, _::62>> = uuid)
  end

  defp assert_decoded(events, %Batch{} = batch) do
    assert length(batch.events) == length(events)
    assert batch.warnings == []
    contexts = Enum.map(batch.contexts, &:json.decode/1)

    for {e, decoded} <- Enum.zip(events, batch.events) do
      {name, ts, anon, app_user, session, ctx, consent, uuid, props, set, set_once, unset, groups} =
        decoded

      assert {name, ts, anon, app_user, session, consent} ==
               {e.event, e.ts, e[:anonymous_id], e[:app_user_id], e[:session_id],
                Map.get(e, :consent, 0x4001)}

      assert (ctx && Enum.at(contexts, ctx)) == (e[:context] && KPK.json(e.context))
      assert :json.decode(props) == KPK.json(Map.merge(e[:context] || %{}, e.properties))
      assert decode_json(set) == (e[:set] && KPK.json(e.set))
      assert decode_json(set_once) == (e[:set_once] && KPK.json(e.set_once))
      assert unset == (e[:unset] || [])
      assert groups == (e[:groups] || [])

      assert_uuid(e, uuid)
    end

    uuids = Enum.map(batch.events, &elem(&1, 7))
    assert length(Enum.uniq(uuids)) == length(uuids)
  end

  defp decode_json(nil), do: nil
  defp decode_json(json), do: :json.decode(json)
end
