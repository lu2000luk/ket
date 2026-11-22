defmodule Ket.AI.RedactTest do
  # 04 §12.1 to §12.3: the detectors, stable placeholders, media placeholders, masking, SSE, custom patterns,
  # the log level resolution, settings validation, cost and the capture buffer.
  use ExUnit.Case, async: true

  alias Ket.AI.{Capture, Cost, LogLevel, Redact, Settings}

  defp r(s, st \\ Redact.new()), do: Redact.string(s, st)
  defp red(s), do: s |> r() |> elem(0)

  # a Ket key with a valid CRC suffix, built like Ket.Keys does
  defp ket_key do
    body = "ket_sk_" <> String.duplicate("A", 30)
    alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

    sum =
      Enum.reduce(1..6, {:erlang.crc32(body), ""}, fn _, {n, acc} ->
        {div(n, 62), <<:binary.at(alphabet, rem(n, 62)), acc::binary>>}
      end)
      |> elem(1)

    body <> sum
  end

  test "every built-in detector" do
    assert red("mail ana.b+x@example.co.uk now") == "mail [EMAIL_1] now"
    assert red("card 4111 1111 1111 1111 ok") == "card [CARD_1] ok"
    assert red("not a card 4111 1111 1111 1112") == "not a card 4111 1111 1111 1112"
    assert red("iban GB82 WEST 1234 5698 7654 32.") == "iban [IBAN_1]."
    assert red("bad GB82 WEST 1234 5698 7654 33") =~ "GB82"
    assert red("ssn 078-05-1120") == "ssn [SSN_1]"
    assert red("ssn 666-05-1120 and 900-12-3456 and 078-00-1120") =~ "666-05-1120"

    assert red("from 192.168.10.200 and 2001:0db8:85a3:0000:0000:8a2e:0370:7334") ==
             "from [IP_1] and [IP_2]"

    assert red("ip6 fe80::1ff:fe23:4567:890a here") == "ip6 [IP_1] here"
    assert red("call +39 06 1234 5678 or (415) 555-0132") == "call [PHONE_1] or [PHONE_2]"

    assert red("dates 2026-11-22 10:30 and ids 1700000000") ==
             "dates 2026-11-22 10:30 and ids 1700000000"

    assert red("key sk-proj-abcdefghijklmnopqrstuvwx1234") == "key [SECRET_1]"

    assert red("aws AKIAIOSFODNN7EXAMPLE gh ghp_" <> String.duplicate("a", 36)) ==
             "aws [SECRET_1] gh [SECRET_2]"

    assert red("jwt eyJhbGciOi.eyJzdWIiOiIx.c2lnbmF0dXJl") == "jwt [SECRET_1]"
    assert red("ket #{ket_key()}") == "ket [SECRET_1]"
    # a ket_ token with a wrong checksum is not a key
    assert red("ket ket_sk_" <> String.duplicate("A", 36)) =~ "ket_sk_"
  end

  test "the same value gets the same placeholder within one state" do
    {a, st} = r("a@b.io wrote to c@d.io")
    {b, st} = r("reply to c@d.io and a@b.io", st)
    assert a == "[EMAIL_1] wrote to [EMAIL_2]"
    assert b == "reply to [EMAIL_2] and [EMAIL_1]"
    assert Redact.summary(st) == %{"EMAIL" => 2}
  end

  test "JSON walks string values only; media and vectors become placeholders" do
    png = Base.encode64(:binary.copy(<<1, 2, 3>>, 200))

    body = %{
      "a@b.io" => "key stays",
      "messages" => [
        %{
          "role" => "user",
          "name" => "Ana",
          "content" => [%{"type" => "text", "text" => "I am a@b.io"}]
        },
        %{"type" => "image_url", "image_url" => %{"url" => "data:image/png;base64," <> png}},
        %{"source" => %{"type" => "base64", "media_type" => "audio/wav", "data" => png}}
      ],
      "embedding" => Enum.map(1..32, &(&1 / 10)),
      "n" => 3
    }

    {out, st} = body |> Redact.media() |> Redact.json(Redact.new())
    assert out["a@b.io"] == "key stays"

    assert get_in(out, ["messages", Access.at(0), "content", Access.at(0), "text"]) ==
             "I am [EMAIL_1]"

    media = get_in(out, ["messages", Access.at(1), "image_url", "url", "$media"])

    assert media["mime"] == "image/png" and media["bytes"] == 600 and
             byte_size(media["sha256"]) == 64

    assert get_in(out, ["messages", Access.at(2), "source", "data", "$media", "mime"]) ==
             "audio/wav"

    assert out["embedding"] == %{"$vector" => %{"dims" => 32}}
    assert out["n"] == 3
    assert Redact.summary(st) == %{"EMAIL" => 1}

    masked = Redact.mask(out)
    msg = get_in(masked, ["messages", Access.at(0)])
    assert msg["role"] == "user" and msg["name"] == "[MASKED 3 chars]"

    assert get_in(msg, ["content", Access.at(0)]) == %{
             "type" => "text",
             "text" => "[MASKED 14 chars]"
           }

    assert get_in(masked, ["messages", Access.at(1), "image_url", "url", "$media"]) == media

    assert Redact.mask(%{"type" => "tool_use", "name" => "lookup", "input" => %{"q" => "x"}}) ==
             %{"type" => "tool_use", "name" => "lookup", "input" => %{"q" => "[MASKED 1 chars]"}}
  end

  test "SSE: every data payload is redacted and re-encoded, other lines kept" do
    sse =
      "event: content_block_delta\r\ndata: {\"delta\":{\"text\":\"write to a@b.io\"}}\r\n\r\n" <>
        ": ping\n\ndata: [DONE]\n\n"

    {out, st} = Redact.sse(sse, Redact.new(), &Redact.json/2)
    assert out =~ "event: content_block_delta\r\n"
    assert out =~ ~s(data: {"delta":{"text":"write to [EMAIL_1]"}}\r\n)
    assert out =~ ": ping\n\ndata: [DONE]\n\n"
    assert Redact.summary(st) == %{"EMAIL" => 1}
    assert Redact.mask_sse(out) =~ ~s("text":"[MASKED 18 chars]")
  end

  test "custom patterns: validated, compiled, applied with their label" do
    assert {:ok, [p]} =
             Settings.validate_patterns([%{"name" => "ORDER", "pattern" => "ORD-\\d{6}"}])

    assert {:ok, [%{"name" => "CUSTOM"}]} = Settings.validate_patterns(["(?i)secret word"])
    assert {:error, _} = Settings.validate_patterns(["(a)\\1"])
    assert {:error, _} = Settings.validate_patterns(["(?=x)y"])
    assert {:error, _} = Settings.validate_patterns(["(unclosed"])
    assert {:error, _} = Settings.validate_patterns([%{"name" => "lower", "pattern" => "x"}])
    assert {:error, _} = Settings.validate_patterns(List.duplicate("x", 21))

    st = Redact.new(Settings.compile([p]))
    assert {"order [ORDER_1] for [EMAIL_1]", _} = Redact.string("order ORD-123456 for a@b.io", st)
    # catastrophic backtracking hits the match limit instead of hanging
    {:ok, [slow]} = Settings.validate_patterns(["(x+x+)+y"])
    st = Redact.new(Settings.compile([slow]))
    assert {_, _} = Redact.string(String.duplicate("x", 5_000), st)
  end

  test "log level: env, header (sk raises or lowers, vk only lowers), script, opt-out cap, consent" do
    assert LogLevel.resolve("metadata", nil, :sk) == {:metadata, :env}
    assert LogLevel.resolve("metadata", "full", :sk) == {:full, :header}
    assert LogLevel.resolve("metadata", "none", :sk) == {:none, :header}
    assert LogLevel.resolve("metadata", "full", :vk) == {:metadata, :env}
    assert LogLevel.resolve("full", "metadata", :vk) == {:metadata, :header}
    assert LogLevel.resolve("metadata", "bogus", :sk) == {:metadata, :env}
    assert LogLevel.resolve("metadata", "none", :sk, :full) == {:full, :script}
    assert LogLevel.resolve("full", nil, :sk, nil, true) == {:metadata, :opt_out}
    assert LogLevel.resolve("metadata", "full", :sk, :full, true) == {:metadata, :opt_out}
    assert LogLevel.resolve("none", nil, :sk, nil, true) == {:none, :env}
    assert LogLevel.consent_denied?(Integer.to_string(0x4000))
    refute LogLevel.consent_denied?(Integer.to_string(0x4010))
    refute LogLevel.consent_denied?("0")
    refute LogLevel.consent_denied?("junk")
  end

  test "settings fall back to the defaults; cost prefers the provider-reported one" do
    assert Settings.effective(nil) == Settings.defaults()

    assert Settings.effective(%{"ai" => %{"log_level" => "loud", "body_retention_days" => 0}}) ==
             Settings.defaults()

    usage = %{input: 1_000, output: 500, cache_read: 2_000, cache_write_5m: 0, cache_write_1h: 0}
    assert Cost.of(nil, nil, :oa_chat) == 0

    assert Cost.of(Map.put(usage, :upstream_cost_micros, 77), %{"price_input" => 1}, :oa_chat) ==
             77

    assert Cost.of(usage, nil, :oa_chat) == 0
    # $3/M in, $15/M out, $0.30/M cache read, 10 µ$ per request
    prices = %{
      "price_input" => 3_000_000,
      "price_output" => 15_000_000,
      "price_cache_read" => 300_000,
      "price_request" => 10
    }

    assert Cost.of(usage, prices, :oa_chat) == 3_000 + 7_500 + 600 + 10
  end

  test "the capture buffer spills past 256 KB and stops at its cap" do
    small = Capture.new(1_000) |> Capture.add("ab") |> Capture.add(["c", "d"])
    assert Capture.take(small) == {"abcd", false}

    chunk = :binary.copy("x", 100_000)
    big = Enum.reduce(1..4, Capture.new(1_000_000), fn _, c -> Capture.add(c, chunk) end)
    assert big.path != nil and File.exists?(big.path)
    assert {bin, false} = Capture.take(big)
    assert byte_size(bin) == 400_000
    refute File.exists?(big.path)

    capped = Enum.reduce(1..3, Capture.new(250_000), fn _, c -> Capture.add(c, chunk) end)
    assert {bin, true} = Capture.take(capped)
    assert byte_size(bin) == 200_000
  end

  test "review #79: fail closed on the match limit, no empty-match patterns, clamped upstream cost" do
    {:ok, pats} = Settings.validate_patterns([%{"name" => "SLOW", "pattern" => "(a+)+b"}])
    st = Redact.new(Settings.compile(pats))
    assert {"[REDACTION_FAILED]", _} = Redact.string(String.duplicate("a", 40) <> "cb", st)
    assert {"[SLOW_1] [SLOW_1]", _} = Redact.string("ab ab", st)

    assert {:error, %{code: :invalid_input}} = Settings.validate_patterns([~S"\d*"])
    assert {:error, %{code: :invalid_input}} = Settings.validate_patterns(["x?"])
    assert {:ok, _} = Settings.validate_patterns([~S"\d+"])

    assert %{upstream_cost_micros: 4_000_000_000_000_000_000} =
             Ket.AI.Usage.normalize(:oa_chat, %{"cost" => 1.0e300})

    assert %{upstream_cost_micros: 1_500_000} = Ket.AI.Usage.normalize(:oa_chat, %{"cost" => 1.5})
  end
end
