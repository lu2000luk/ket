# S-AI-1: N concurrent SSE streams through a passthrough proxy. See docs/spikes/S-AI-1.md.
# Usage: server/bench/s_ai_1/run.sh N [--rate 10] [--seconds 60] [--probes 200] [--ramp 1000]
{opts, [n], _} =
  OptionParser.parse(System.argv(),
    strict: [rate: :integer, seconds: :integer, probes: :integer, ramp: :integer]
  )

n = String.to_integer(n)
rate = opts[:rate] || 10
seconds = opts[:seconds] || 60
probes = opts[:probes] || 200
ramp = opts[:ramp] || 1000
harness = Path.expand("harness.exs", __DIR__)

Code.require_file(harness)
dir = Path.join(System.tmp_dir!(), "s_ai_1_#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)
SAI1.write_certs(dir)

# The mock and load client run in a peer VM so only the proxy (Bandit in, Finch out, :ssl) is in this one.
{:ok, peer, _} = :peer.start(%{connection: :standard_io, args: [~c"-pa" | :code.get_path()]})
call = fn m, f, a -> :peer.call(peer, m, f, a, 600_000) end
{:ok, _} = call.(:application, :ensure_all_started, [:elixir])
call.(Code, :require_file, [harness])
:ok = call.(SAI1.Mock, :start, [dir, rate, seconds])
:ok = SAI1.Proxy.start(n + 200)

base = SAI1.Measure.snapshot()
IO.puts("opening #{n} streams (#{rate} chunks/s each, #{seconds}s)...")
opened = call.(SAI1.Client, :open, [n, ramp])
IO.inspect(opened, label: "opened")
Process.sleep(2000)
load = SAI1.Measure.snapshot()
{direct, proxy} = call.(SAI1.Client, :probe, [probes])
chunks = call.(SAI1.Client, :finish, [])

per = fn a, b -> div(a - b, max(opened.established, 1)) end
IO.puts("\n== memory delta per established stream (bytes), proxy VM only ==")
IO.puts("total BEAM : #{per.(load.mem.total, base.mem.total)}")

IO.puts(
  "processes  : #{per.(load.mem.processes, base.mem.processes)}   binary: #{per.(load.mem.binary, base.mem.binary)}   system: #{per.(load.mem.system, base.mem.system)}"
)

if load.rss,
  do:
    IO.puts(
      "OS RSS     : #{per.(load.rss, base.rss)}   (total RSS #{div(load.rss, 1_048_576)} MiB)"
    )

IO.puts(
  "processes created per stream: #{(load.procs - base.procs) / max(opened.established, 1)}   ports: #{(load.ports - base.ports) / max(opened.established, 1)}"
)

for {g, {c, b}} <- Enum.sort(load.groups) do
  {c0, b0} = Map.get(base.groups, g, {0, 0})
  IO.puts("  group #{g}: #{c - c0} procs, #{per.(b, b0)} B/stream")
end

[d, p] = for l <- [direct, proxy], do: Enum.sort(l)

[d50, d99, p50, p99] = [
  SAI1.Measure.pct(d, 0.5),
  SAI1.Measure.pct(d, 0.99),
  SAI1.Measure.pct(p, 0.5),
  SAI1.Measure.pct(p, 0.99)
]

IO.puts("\n== TTFT under load of #{opened.established} streams (µs, #{length(p)} probes) ==")
IO.puts("direct p50/p99: #{d50}/#{d99}   proxy p50/p99: #{p50}/#{p99}")
IO.puts("overhead p50: #{p50 - d50} µs   p99: #{p99 - d99} µs   (P10: 1000 / 5000)")
IO.puts("chunks relayed to streams: #{chunks}")
:peer.stop(peer)
File.rm_rf!(dir)
