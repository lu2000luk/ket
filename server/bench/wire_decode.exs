# P5 / I3 (01 §11.1, 02 §16): KPK body decode through the ket_wire NIF on one core (spike S4).
#
#   cd server && mix run --no-start bench/wire_decode.exs          # Windows: scripts/dmix run --no-start bench/wire_decode.exs
#   ... bench/wire_decode.exs quick                                # smoke run, numbers meaningless
#
# The BEAM is pinned to 1 scheduler and 1 dirty CPU scheduler, so ips × events is events/s/core.
# Inputs are decompressed bodies (decompression is not part of P5), decoded straight by the NIF on
# the scheduler Ket.Wire would pick for them.
Code.ensure_loaded?(Ket.Fixtures.KPK) or
  Code.require_file("../test/support/fixtures/kpk.ex", __DIR__)

alias Ket.Fixtures.KPK
alias Ket.Wire.Native

quick? = System.argv() == ["quick"]
:erlang.system_flag(:schedulers_online, 1)
:erlang.system_flag(:dirty_cpu_schedulers_online, 1)

inputs =
  for {name, events} <- [
        {"web-50", KPK.web_events(50)},
        {"web-200", KPK.web_events(200)},
        {"web-1000", KPK.web_events(1000)},
        {"max-size", KPK.max_size_events()}
      ],
      into: %{} do
    body = KPK.body(events)
    decode = if Ket.Wire.dirty?(length(events), byte_size(body)), do: :decode_dirty, else: :decode
    {:ok, _, _, _, _, [], [], nil} = apply(Native, decode, [body, KPK.batch_id(), nil])
    {name, {decode, body, length(events)}}
  end

suite =
  Benchee.run(
    %{"decode" => fn {decode, body, _} -> apply(Native, decode, [body, KPK.batch_id(), nil]) end},
    inputs: inputs,
    warmup: if(quick?, do: 0.01, else: 2),
    time: if(quick?, do: 0.01, else: 10),
    memory_time: 0
  )

IO.puts("\nS4 budget check (01 §14):")

for %{input_name: name, run_time_data: %{statistics: stats}} <- suite.scenarios do
  {decode, body, count} = inputs[name]
  rate = round(stats.ips * count)
  median_ms = stats.median / 1_000_000

  verdict =
    cond do
      name == "web-50" and rate >= 1_500_000 -> "PASS (≥ 1.5M events/s/core)"
      name == "web-50" -> "MISS (< 1.5M events/s/core)"
      decode == :decode_dirty -> "PASS (runs on a dirty CPU scheduler)"
      median_ms <= 1 -> "PASS (≤ 1 ms on a normal scheduler)"
      true -> "MISS (> 1 ms on a normal scheduler)"
    end

  IO.puts(
    "  #{name}: #{count} events, #{byte_size(body)} B body, #{decode}: " <>
      "#{rate} events/s/core, median #{Float.round(median_ms, 3)} ms -> #{verdict}"
  )
end
