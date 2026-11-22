defmodule Ket.Crashes.EnvelopeTest do
  use ExUnit.Case, async: true

  alias Ket.Crashes.Envelope

  # attachments kept in memory; every sink call runs in the parsing (test) process
  defmodule Sink do
    @moduledoc false
    def open(%{"filename" => "full"}), do: :drop
    def open(h), do: {:ok, %{data: [], name: h["filename"]}}

    def write(%{name: "broken"} = h, _data) do
      abort(h)
      :drop
    end

    def write(h, data), do: {:ok, %{h | data: [h.data | data]}}
    def close(h), do: {:ok, %{data: IO.iodata_to_binary(h.data), name: h.name}}
    def abort(h), do: send(self(), {:aborted, h.name})
    def delete(ref), do: send(self(), {:deleted, ref.name})
  end

  @header ~s({"event_id":"9ec79c33ec9942ab8353589fcb2e04dc","sdk":{"name":"t","version":"1"}})
  @event ~s({"message":"hi","level":"error"})

  defp parse(body, enc \\ nil, opts \\ []),
    do: Envelope.stream_parse([body], enc, Keyword.put_new(opts, :sink, Sink))

  defp types({:ok, r}), do: Enum.map(r.items, & &1.type)

  defp env(items), do: Enum.join([@header | items], "\n")

  describe "framing" do
    test "items without length end at the next newline or the body (Sentry JS writes no final newline)" do
      {:ok, r} = parse(env([~s({"type":"event"}), @event]))
      assert [%{type: "event", payload: @event}] = r.items
      assert r.header["event_id"] == "9ec79c33ec9942ab8353589fcb2e04dc"
      assert r.warnings == %{}
    end

    test "items with length may contain newlines; the final newline is optional" do
      payload = ~s({"message":"a\\nb",\n"level":"info"})
      item = ~s({"type":"event","length":#{byte_size(payload)}})

      for tail <- ["", "\n"] do
        {:ok, r} = parse(env([item, payload]) <> tail)
        assert [%{payload: ^payload}] = r.items
      end
    end

    test "a header-only envelope (with or without its newline) has no items" do
      assert {:ok, %{items: [], header: %{"sdk" => _}}} = parse(@header)
      assert {:ok, %{items: []}} = parse(@header <> "\n")
      assert {:ok, %{items: []}} = parse(@header <> "\n\n\n")
    end

    test "a missing or invalid envelope header fails the request" do
      for body <- ["", "\n", "not json\n", "[1,2]\n", "\"s\"\n", <<0xFF, 0xFE, ?\n>>] do
        assert parse(body) == {:error, :invalid_envelope}, inspect(body)
      end

      long = ~s({"a":") <> String.duplicate("x", 70_000) <> ~s("}\n)
      assert parse(long) == {:error, :invalid_envelope}
    end

    test "attachments stream to the sink, newlines and all" do
      data = "a\nb\n\nc" <> :crypto.strong_rand_bytes(1000)

      att =
        ~s({"type":"attachment","length":#{byte_size(data)},"filename":"f.bin","attachment_type":"event.attachment"})

      {:ok, r} = parse(env([~s({"type":"event"}), @event, att, data]))
      assert ["event", "attachment"] = types({:ok, r})
      assert [_, %{ref: %{data: ^data, name: "f.bin"}, size: size}] = r.items
      assert size == byte_size(data)
    end

    test "unknown, deferred and extra items are skipped unread and counted; sessions are kept" do
      tx = ~s({"type":"transaction"}\n{"spans":[]})
      profile = ~s({"type":"profile","length":5}\nab\ncd)
      sessions = ~s({"type":"sessions"}\n{"aggregates":[]})
      session = ~s({"type":"session","length":2}\n{})
      feedback = ~s({"type":"feedback"}\n{"contexts":{}})
      second = ~s({"type":"ket.crash"}\n{})
      report = ~s({"type":"client_report"}\n{"discarded_events":[]})

      {:ok, r} =
        parse(
          env([
            ~s({"type":"event"}),
            @event,
            tx,
            profile,
            sessions,
            session,
            feedback,
            second,
            report
          ])
        )

      # session items are kept for release health (#87); feedback is still deferred
      assert types({:ok, r}) == ["event", "sessions", "session", "client_report"]
      assert r.warnings == %{unsupported_item: 2, deferred_item: 1, extra_event: 1}
    end

    test "an item over its limit is skipped unread, the next one is parsed" do
      big = String.duplicate("x", 1_048_577)
      declared = ~s({"type":"event","length":#{byte_size(big)}})
      {:ok, r} = parse(env([declared, big, ~s({"type":"client_report"}), "{}"]))
      assert r.warnings == %{item_too_large: 1}
      assert types({:ok, r}) == ["client_report"]

      # without length: the line is too long, the next item is still read
      {:ok, r} =
        parse(
          env([
            ~s({"type":"client_report"}),
            String.duplicate("y", 20_000),
            ~s({"type":"event"}),
            @event
          ])
        )

      assert r.warnings == %{item_too_large: 1}
      assert types({:ok, r}) == ["event"]

      att = ~s({"type":"attachment","length":#{21 * 1024 * 1024}})
      assert {:ok, %{warnings: %{item_too_large: 1}}} = parse(env([att]) <> "\n")

      # minidumps may be larger, until the body runs out
      dump =
        ~s({"type":"attachment","attachment_type":"event.minidump","length":#{21 * 1024 * 1024}})

      assert {:ok, %{warnings: %{truncated: 1}}} = parse(env([dump, "abc"]))
      assert_received {:aborted, nil}
    end

    test "an attachment without length, or one the sink refuses, is dropped alone" do
      {:ok, r} =
        parse(
          env([
            ~s({"type":"attachment"}),
            "raw",
            ~s({"type":"attachment","length":3,"filename":"full"}),
            "abc",
            ~s({"type":"attachment","length":3,"filename":"broken"}),
            "abc",
            ~s({"type":"event"}),
            @event
          ])
        )

      assert types({:ok, r}) == ["event"]
      assert r.warnings == %{invalid_item: 1, attachment_dropped: 2}
      assert_received {:aborted, "broken"}
    end

    test "a zero-length item" do
      {:ok, r} =
        parse(env([~s({"type":"event","length":0}), "", ~s({"type":"client_report","length":0})]))

      assert [%{payload: ""}, %{payload: ""}] = r.items
    end

    test "the header callback authorizes before any item is read" do
      reject = fn _ -> {:error, :nope} end

      assert parse(env([~s({"type":"event"}), @event]), nil, on_header: reject) ==
               {:error, {:rejected, :nope}}

      ok = fn h -> {:ok, h["sdk"]["name"]} end
      assert {:ok, %{ctx: "t"}} = parse(env([]), nil, on_header: ok)
    end

    test "a ctx with attachment_limits sets the per-environment attachment limits" do
      limits = fn a, m ->
        fn _ -> {:ok, %{attachment_limits: %{attachment: a, minidump: m}}} end
      end

      att = ~s({"type":"attachment","length":4,"filename":"a.txt"})

      dump =
        ~s({"type":"attachment","length":4,"attachment_type":"event.minidump","filename":"d"})

      body = env([att, "abcd", dump, "wxyz"])

      assert {:ok, %{warnings: %{item_too_large: 2}, items: []}} =
               parse(body, nil, on_header: limits.(3, 3))

      assert {:ok, %{warnings: w, items: [%{type: "attachment", size: 4}]}} =
               parse(body, nil, on_header: limits.(4, 0))

      assert w == %{item_too_large: 1}

      # never above the 100 MiB ceiling, whatever the ctx says
      big = ~s({"type":"attachment","length":#{101 * 1024 * 1024}})

      assert {:ok, %{warnings: %{item_too_large: 1}}} =
               parse(env([big]) <> "\n", nil, on_header: limits.(1_000_000_000, 1_000_000_000))
    end

    test "a prefix is parsed before the body (the legacy /store/ endpoint)" do
      gz = :zlib.gzip(@event)

      assert {:ok, %{items: [%{payload: @event}]}} =
               parse(gz, "gzip", prefix: ~s({}\n{"type":"event"}\n))
    end

    test "with :rest the prefixed event ends only with the body (pretty-printed /store/ JSON)" do
      pretty = ~s({\n  "message": "hi",\n  "level": "error"\n}\n)
      prefix = ~s({}\n{"type":"event"}\n)

      assert {:ok, %{items: [%{payload: ^pretty}], warnings: %{}}} =
               parse(pretty, nil, prefix: prefix, rest: true)

      assert {:ok, %{items: [], warnings: %{item_too_large: 1}}} =
               parse(String.duplicate(" ", 1_100_000), nil, prefix: prefix, rest: true)
    end
  end

  describe "hostile input" do
    test "a body cut inside a payload drops that item and keeps the earlier ones" do
      att = ~s({"type":"attachment","length":100,"filename":"a"})
      {:ok, r} = parse(env([~s({"type":"event"}), @event, att, "short"]))
      assert types({:ok, r}) == ["event"]
      assert r.warnings == %{truncated: 1}
      assert_received {:aborted, "a"}

      # cut inside an item header line
      {:ok, r} = parse(env([~s({"type":"event"}), @event]) <> ~s(\n{"type":"clie))
      assert types({:ok, r}) == ["event"]
      assert r.warnings == %{truncated: 1}
    end

    test "a lying length: too long runs out, too short loses the framing; earlier items survive" do
      p1 = ~s({"type":"event","length":#{byte_size(@event)}})
      long = ~s({"type":"client_report","length":1000})
      {:ok, r} = parse(env([p1, @event, long, "{}"]))
      assert types({:ok, r}) == ["event"]
      assert r.warnings == %{truncated: 1}

      short = ~s({"type":"client_report","length":3})

      {:ok, r} =
        parse(env([p1, @event, short, ~s({"discarded_events":[]}), ~s({"type":"event"}), "{}"]))

      assert types({:ok, r}) == ["event", "client_report"]
      assert r.warnings == %{truncated: 1}
    end

    test "item headers that are not objects with a string type, or a bad length, stop parsing" do
      for bad <- [
            ~s([1]),
            ~s({"type":1}),
            ~s({"type":"event","length":-1}),
            ~s({"type":"event","length":"3"}),
            "{"
          ] do
        {:ok, r} =
          parse(env([~s({"type":"event"}), @event, bad, "x", ~s({"type":"client_report"}), "{}"]))

        assert types({:ok, r}) == ["event"], bad
        assert r.warnings == %{truncated: 1}
      end
    end

    test "invalid UTF-8 in an item header stops parsing; in a payload it is kept for the decoder to reject" do
      {:ok, r} =
        parse(env([~s({"type":"event"}), @event, <<"{\"type\":\"", 0xC3, 0x28, "\"}">>, "{}"]))

      assert r.warnings == %{truncated: 1}

      bad = <<"{\"message\":\"", 0xFF, "\"}">>
      assert {:ok, %{items: [%{payload: ^bad}]}} = parse(env([~s({"type":"event"}), bad]))
    end

    test "10k tiny items: parsing stops at 100" do
      items = for _ <- 1..10_000, do: ~s({"type":"x"}\n)
      {:ok, r} = parse(env(items))
      assert r.items == []
      assert r.warnings == %{unsupported_item: 100, too_many_items: 1}
    end

    test "a deeply nested item header is a framing error, not a crash" do
      deep = String.duplicate("[", 60_000)
      {:ok, r} = parse(env([~s({"type":"event"}), @event, deep, "{}"]))
      assert r.warnings == %{truncated: 1}
    end

    test "decompression bombs: the ratio guard and the inflated cap" do
      zeros = String.duplicate(<<0>>, 8 * 1024 * 1024)
      att = ~s({"type":"attachment","length":#{byte_size(zeros)},"filename":"z"})
      body = env([att, zeros])

      for {enc, data} <- [
            {"gzip", :zlib.gzip(body)},
            {"deflate", :zlib.compress(body)},
            {"zstd", zstd(body)}
          ] do
        assert byte_size(data) < 80_000
        assert parse(data, enc) == {:error, :payload_too_large}, enc
        assert_received {:aborted, "z"}
      end
    end

    test "compressed bodies over 25 MiB are refused" do
      chunk = String.duplicate("a", 1024 * 1024)
      {:ok, p} = Envelope.new(nil, sink: Sink, prefix: ~s({}
{"type":"x"}
))
      p = Enum.reduce(1..25, p, fn _, p -> elem(Envelope.feed(p, chunk), 1) end)
      assert %Envelope{stage: :skip_line} = p
      assert {:error, :payload_too_large, _} = Envelope.feed(p, "x")
    end

    test "inflated bodies over 120 MiB are refused even at a modest ratio" do
      # random 0/1 characters compress about 7:1, far below the ratio guard (and the chunk is longer than the
      # deflate window, so repeating it does not compress better)
      bits = for <<b::1 <- :crypto.strong_rand_bytes(64 * 1024)>>, into: "", do: <<?0 + b>>
      {:ok, p} = Envelope.new("gzip", sink: Sink)
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
      first = :zlib.deflate(z, @header <> "\n" <> ~s({"type":"x"}\n))

      result =
        Enum.reduce_while(1..300, Envelope.feed(p, IO.iodata_to_binary(first)), fn _, {:ok, p} ->
          case Envelope.feed(p, IO.iodata_to_binary(:zlib.deflate(z, bits))) do
            {:ok, p} -> {:cont, {:ok, p}}
            error -> {:halt, error}
          end
        end)

      :zlib.close(z)
      assert {:error, :payload_too_large, p} = result
      assert p.bytes_out > 120 * 1024 * 1024 and p.bytes_in < 25 * 1024 * 1024
    end

    test "corruption after an attachment opened aborts it (the error carries the latest parser)" do
      data = String.duplicate("a", 1_000_000)
      att = ~s({"type":"attachment","length":2000000,"filename":"f"})
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
      gz = IO.iodata_to_binary(:zlib.deflate(z, env([att, data]), :sync))
      :zlib.close(z)

      # 0xFF starts a deflate block of the reserved type 11: a data error after the attachment's bytes
      assert parse(gz <> <<0xFF, 0xFF, 0xFF, 0xFF>>, "gzip") == {:error, :invalid_encoding}
      assert_received {:aborted, "f"}
    end

    test "corrupt compressed data is an encoding error" do
      assert parse("not gzip at all", "gzip") == {:error, :invalid_encoding}
      assert parse("not zstd", "zstd") == {:error, :invalid_encoding}
      assert Envelope.new("br") == {:error, :unsupported_codec}
    end
  end

  describe "chunking and fuzzing" do
    setup do
      data = "x\ny" <> :crypto.strong_rand_bytes(300)

      body =
        env([
          ~s({"type":"event"}),
          @event,
          ~s({"type":"attachment","length":#{byte_size(data)},"filename":"f"}),
          data,
          ~s({"type":"session","length":2}),
          "{}",
          ~s({"type":"client_report"}),
          ~s({"discarded_events":[{"reason":"queue_overflow","category":"error","quantity":2}]})
        ])

      %{body: body, expected: parse(body)}
    end

    test "every split of the body parses the same", %{body: body, expected: expected} do
      for i <- 0..byte_size(body) do
        <<a::binary-size(^i), b::binary>> = body
        assert Envelope.stream_parse([a, b], nil, sink: Sink) == expected, "split at #{i}"
      end

      bytes = for <<c <- body>>, do: <<c>>
      assert Envelope.stream_parse(bytes, nil, sink: Sink) == expected
    end

    test "compressed bodies in random chunks parse the same", %{body: body, expected: expected} do
      for {enc, data} <- [
            {"gzip", :zlib.gzip(body)},
            {"deflate", :zlib.compress(body)},
            {"zstd", zstd(body)}
          ],
          _ <- 1..20 do
        assert Envelope.stream_parse(random_chunks(data), enc, sink: Sink) == expected
      end
    end

    test "mutated and random bodies never raise", %{body: body} do
      :rand.seed(:exsss, {1, 2, 3})

      for _ <- 1..2000 do
        input =
          case :rand.uniform(4) do
            1 -> :crypto.strong_rand_bytes(:rand.uniform(400))
            2 -> mutate(body)
            3 -> binary_part(body, 0, :rand.uniform(byte_size(body)))
            4 -> @header <> "\n" <> :crypto.strong_rand_bytes(:rand.uniform(400))
          end

        result = Envelope.stream_parse(random_chunks(input), nil, sink: Sink)
        assert match?({:ok, %{items: _}}, result) or match?({:error, _}, result)
      end
    end
  end

  defp zstd(data), do: data |> :zstd.compress() |> IO.iodata_to_binary()

  defp mutate(body) do
    Enum.reduce(1..:rand.uniform(5), body, fn _, b ->
      i = :rand.uniform(byte_size(b)) - 1
      <<pre::binary-size(^i), _, post::binary>> = b
      <<pre::binary, Enum.random([?\n, ?{, ?}, ?", ?0, 0xFF, :rand.uniform(255)]), post::binary>>
    end)
  end

  defp random_chunks(""), do: [""]

  defp random_chunks(data) do
    n = :rand.uniform(byte_size(data))
    <<a::binary-size(^n), rest::binary>> = data
    if rest == "", do: [a], else: [a | random_chunks(rest)]
  end
end
