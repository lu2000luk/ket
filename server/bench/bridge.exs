# P13 (03 §5.6, 01 §11): bridge round trip over the unix socket, ETS-backed op, target p50 0.2 ms / p99 1.5 ms.
# Measures the Elixir half (Finch client -> UDS -> Bandit -> inflight lookup + cap + counters -> handler -> JSON);
# the workerd half (shim serialize + host RPC) adds ~20 us and is measured by runtime/spikes (S6).
#
#   cd server && MIX_ENV=test mix run bench/bridge.exs          (dmix on Windows: MIX_ENV=test scripts/dmix run bench/bridge.exs)
#   KET_BENCH_CLIENTS=16 KET_BENCH_CALLS=200000 ...             (defaults 8 clients x 50_000 calls)
defmodule BridgeBench.Noop do
  def call(_call, args), do: {:ok, args}
end

clients = String.to_integer(System.get_env("KET_BENCH_CLIENTS", "8"))
calls = String.to_integer(System.get_env("KET_BENCH_CALLS", "50000"))

dir = Path.join(System.tmp_dir!(), "ket-bench-#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)
File.chmod!(dir, 0o700)
sock = Path.join(dir, "bridge.sock")

Application.put_env(:ket, :bridge_ops, %{"bench.noop" => {nil, {BridgeBench.Noop, :call}}})
{:ok, _} = Ket.Scripts.Runtime.Watchdog.start_link([])
{:ok, _} = Ket.Scripts.Bridge.start_link(sock: sock)
{:ok, _} = Finch.start_link(name: BridgeBench.Finch, pools: %{default: [size: clients, count: 1]})

inv = Ket.ID.generate("inv")
deadline = System.monotonic_time(:millisecond) + :timer.hours(1)

:ets.insert(
  :ket_inflight,
  {inv, {:default, 0}, "boot", deadline, "scv_b:000000000001:00000001", :running}
)

Ket.Scripts.Bridge.put_context(inv, %{
  env_id: Ket.ID.generate("env"),
  project_id: Ket.ID.generate("prj"),
  org_id: Ket.ID.generate("org"),
  scv_id: Ket.ID.generate("scv"),
  max_calls: clients * calls * 2
})

headers = [{"content-type", "application/json"}, {"ket-invocation", inv}]
body = ~s({"args":{"a":1}})
req = Finch.build(:post, "http://bridge/bridge/v1/bench.noop", headers, body, unix_socket: sock)

one = fn ->
  t0 = System.monotonic_time(:microsecond)
  {:ok, %{status: 200}} = Finch.request(req, BridgeBench.Finch)
  System.monotonic_time(:microsecond) - t0
end

# warm up the pool and the code paths
for _ <- 1..2_000, do: one.()

t0 = System.monotonic_time(:millisecond)

lat =
  1..clients
  |> Task.async_stream(fn _ -> for _ <- 1..calls, do: one.() end,
    timeout: :infinity,
    ordered: false
  )
  |> Enum.flat_map(fn {:ok, l} -> l end)
  |> Enum.sort()

secs = (System.monotonic_time(:millisecond) - t0) / 1000
pct = fn p -> Enum.at(lat, min(length(lat) - 1, trunc(length(lat) * p))) end

IO.puts("""
bridge round trip, #{clients} clients x #{calls} calls
  throughput #{round(length(lat) / secs)} calls/s
  p50 #{pct.(0.5)} us   p99 #{pct.(0.99)} us   max #{List.last(lat)} us
  budget: p50 200 us, p99 1500 us (P13; the host adds ~20 us shim and RPC time)
""")
