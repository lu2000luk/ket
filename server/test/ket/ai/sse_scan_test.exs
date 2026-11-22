defmodule Ket.AI.SSE.ScanTest do
  # The passthrough scanner (04 §3.4) and usage normalization (§5.5) against the handwritten golden streams in
  # bench/fixtures/ai/stream: the same usage for any split of the bytes into chunks (§21 property test).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.AI.SSE.Scan
  alias Ket.AI.Usage

  @dir Path.expand("../../../../bench/fixtures/ai/stream", __DIR__)

  @expected %{
    oa_chat:
      {%{input: 20, output: 7, cache_read: 100, reasoning: 2, upstream_cost_micros: 315}, "stop",
       13},
    oa_resp: {%{input: 40, output: 4, cache_read: 10, reasoning: 1}, "completed", 8},
    an_msg:
      {%{input: 30, output: 12, cache_read: 1000, cache_write_5m: 150, cache_write_1h: 50},
       "end_turn", 6},
    gm_gen: {%{input: 32, output: 3, cache_read: 8, reasoning: 8}, "STOP", 5}
  }

  defp fixture(format), do: File.read!(Path.join(@dir, "#{format}.sse"))

  defp scan(format, chunks) do
    chunks
    |> Enum.reduce(Scan.new(format), &Scan.feed(&2, &1, 1))
    |> Scan.finish()
  end

  defp summary(s), do: {Scan.usage(s), s.finish, s.out_bytes, s.events, s.error, s.first_token_at}

  for {format, {usage, finish, bytes}} <- @expected do
    @format format
    @usage usage
    @finish finish
    @bytes bytes

    test "#{format}: usage, finish reason and content bytes" do
      s = scan(@format, [fixture(@format)])
      u = Scan.usage(s)
      assert Map.take(u, Map.keys(@usage)) == @usage
      assert s.finish == @finish
      assert s.out_bytes == @bytes
      assert s.first_token_at == 1
      refute s.error
    end

    test "#{format}: every two-chunk split gives the same result" do
      bin = fixture(@format)
      whole = summary(scan(@format, [bin]))

      for at <- 0..byte_size(bin) do
        {a, b} = :erlang.split_binary(bin, at)
        assert summary(scan(@format, [a, b])) == whole, "split at #{at}"
      end
    end

    property "#{format}: any chunking gives the same result" do
      bin = fixture(@format)
      whole = summary(scan(@format, [bin]))

      check all(cuts <- list_of(integer(0..byte_size(bin)), max_length: 12)) do
        assert summary(scan(@format, split(bin, cuts))) == whole
      end
    end
  end

  defp split(bin, cuts) do
    {chunks, last, _} =
      cuts
      |> Enum.sort()
      |> Enum.reduce({[], bin, 0}, fn cut, {acc, rest, pos} ->
        {a, b} = :erlang.split_binary(rest, cut - pos)
        {[a | acc], b, cut}
      end)

    Enum.reverse([last | chunks])
  end

  test "an error event and an over-long line are noticed" do
    assert scan(:an_msg, ["event: error\ndata: {\"type\":\"error\"}\n\n"]).error
    assert scan(:oa_chat, ["data: {\"error\":{\"message\":\"x\"}}\n\n"]).error
    assert scan(:oa_chat, [:binary.copy("a", 70_000)]).overflow
  end

  test "an over-long line is skipped and the events after it are still scanned" do
    big =
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"inlineData\":{\"data\":\"" <>
        :binary.copy("A", 200_000) <> "\"}}]}}]}

"

    last =
      ~s(data: {"candidates":[{"finishReason":"STOP"}],) <>
        ~s("usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":9}}

)

    # split inside the long line, so it spans several chunks
    {a, b} = String.split_at(big, 70_000)
    s = scan(:gm_gen, [a, b <> last])
    refute s.overflow
    assert s.finish == "STOP"
    assert %{input: 5, output: 9} = Scan.usage(s)
  end

  describe "Usage" do
    test "extract/2 decodes only the usage subtree of a whole body, last one wins" do
      body =
        ~s({"choices":[{"message":{"content":"\\"usage\\":{"},"finish_reason":"length"}],) <>
          ~s("usage":{"prompt_tokens":9,"completion_tokens":2,"cost":0.5}})

      assert {%{"prompt_tokens" => 9} = u, "length"} = Usage.extract(:oa_chat, body)
      assert %{input: 9, output: 2, upstream_cost_micros: 500_000} = Usage.normalize(:oa_chat, u)

      gm =
        ~s({"candidates":[{"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":1}})

      assert {%{"promptTokenCount" => 5}, "STOP"} = Usage.extract(:gm_gen, gm)
      assert {nil, nil} = Usage.extract(:an_msg, ~s({"type":"message"}))
    end

    test "normalize/2 subtracts cached and written prompt tokens (OA) and maps Anthropic cache writes" do
      assert %{input: 70, cache_read: 20, cache_write_5m: 10} =
               Usage.normalize(:oa_chat, %{
                 "prompt_tokens" => 100,
                 "completion_tokens" => 1,
                 "prompt_tokens_details" => %{"cached_tokens" => 20, "cache_write_tokens" => 10}
               })

      # older Anthropic responses report only the total written
      assert %{cache_write_5m: 40, cache_write_1h: 0} =
               Usage.normalize(:an_msg, %{
                 "input_tokens" => 1,
                 "cache_creation_input_tokens" => 40
               })

      assert Usage.normalize(:oa_chat, nil) == nil
    end
  end
end
