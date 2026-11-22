# AI16 (04 §19): redaction of a 32 KB chat body off the hot path, on one core (target 2k bodies/s/core, p50 0.3 ms,
# p99 1.5 ms): media placeholders, every built-in detector, JSON re-encode and zstd level 3, as
# `Ket.AI.Observe.Writer` does per side. Writes medians and p99 (ns) to $KET_BENCH_OUT for `mix ket.bench.compare`.
#
#   cd server && mix run --no-start bench/ai_redact.exs     # Windows: scripts/dmix run --no-start bench/ai_redact.exs
alias Ket.AI.Redact

out = System.get_env("KET_BENCH_OUT", "tmp/bench/ai_redact.json")
:erlang.system_flag(:schedulers_online, 1)

sentence =
  "Hi, I am Ana (ana.rossi@example.com, +39 06 1234 5678); my card 4111 1111 1111 1111 was charged twice " <>
    "from 192.168.10.200. Can you check order 7741 and explain the refund policy in detail? "

turn = fn i ->
  %{"role" => if(rem(i, 2) == 0, do: "user", else: "assistant"), "content" => sentence}
end

messages = Enum.map(1..160, turn)

body =
  :json.encode(%{"model" => "anthropic/claude-sonnet-5-5", "messages" => messages})
  |> IO.iodata_to_binary()

IO.puts("body: #{byte_size(body)} bytes")

redact = fn ->
  {t, _st} = body |> :json.decode() |> Redact.media() |> Redact.json(Redact.new())
  t |> :json.encode() |> IO.iodata_to_binary() |> :zstd.compress(%{compressionLevel: 3})
end

suite =
  Benchee.run(%{"redact_32kb" => redact},
    warmup: 2,
    time: 10,
    memory_time: 0,
    print: [fancy_config: false]
  )

stats =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
