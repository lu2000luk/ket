# S5-S7 entry point. Usage (via run.sh): check | s5 | s6 | s7  [--n N] [--conc C] [--memory-mib M]
# `check` is the functional pass/fail; s5/s6/s7 are the deferred measurement modes (numbers are JSON on stdout).
{opts, [mode], _} =
  OptionParser.parse(System.argv(), strict: [n: :integer, conc: :integer, memory_mib: :integer])

Code.require_file("harness.exs", __DIR__)

n = opts[:n] || 200
mem = (opts[:memory_mib] || 256) * 1024 * 1024
{proc, base} = S57.boot(memory_max: mem)
sock = fn -> S57.Proc.info(proc).sock end

echo = ~S"""
import { WorkerEntrypoint } from "cloudflare:workers";
export default class extends WorkerEntrypoint {
  async invoke(a, inv) {
    const r = await this.env.BRIDGE.fetch("http://bridge/bridge/v1/echo",
      { method: "POST", headers: { "ket-invocation": inv }, body: JSON.stringify(a) });
    return await r.json();
  }
}
"""

spin = ~S"""
import { WorkerEntrypoint } from "cloudflare:workers";
export default class extends WorkerEntrypoint { invoke() { for (;;) {} } }
"""

hog = ~S"""
import { WorkerEntrypoint } from "cloudflare:workers";
export default class extends WorkerEntrypoint {
  invoke() { const keep = []; for (;;) keep.push(new Uint8Array(16 << 20).fill(1)); }
}
"""

check = fn name, ok, detail ->
  IO.puts("#{if ok, do: "PASS", else: "FAIL"} #{name}: #{inspect(detail)}")
  unless ok, do: System.at_exit(fn _ -> exit({:shutdown, 1}) end)
end

# kill -> next ready, in ms (what S5 and S7 call "restart")
restart_ms = fn ->
  t0 = System.monotonic_time()
  S57.Proc.kill(proc)
  receive do: ({:proc, :down, _} -> :ok)
  S57.Proc.await_ready()
  S57.Watchdog.ms(t0)
end

case mode do
  "check" ->
    # S5: limits applied, read back from the cgroup of the live daemon
    cg =
      "/sys/fs/cgroup/" <>
        (S57.Proc.info(proc).daemon |> MuonTrap.Daemon.cgroup_path() |> String.trim_leading("/"))

    got =
      for f <- ~w(memory.max cpu.max memory.oom.group pids.max),
          into: %{},
          do: {f, S57.Cgroup.read(cg, f)}

    want = %{
      "memory.max" => "#{mem}",
      "cpu.max" => "200000 100000",
      "memory.oom.group" => "1",
      "pids.max" => "64"
    }

    check.("S5 limits applied", got == want, got)

    comms =
      for p <- cg |> S57.Cgroup.read("cgroup.procs") |> String.split(),
          do: File.read!("/proc/#{p}/comm") |> String.trim()

    check.("S5 workerd is in the cgroup", "workerd" in comms, comms)

    # S5: exceeding memory.max OOM-kills the group and the process comes back
    boot0 = S57.Proc.info(proc).boot
    res = S57.Client.invoke(sock.(), "hog", hog, %{}, 30_000)

    receive do: ({:proc, :down, r} ->
                   check.("S5 OOM kills the process", true, {res |> elem(0), r}))

    S57.Proc.await_ready()
    events = S57.Cgroup.read(base, "memory.events")

    check.(
      "S5 kernel recorded the OOM kill (memory.events)",
      Regex.match?(~r/oom_kill [1-9]/, events),
      events
    )

    check.(
      "S5 process restarted (new boot)",
      S57.Proc.info(proc).boot != boot0,
      S57.Proc.info(proc).boot
    )

    # S6: a bridge call round-trips over UDS with the right payload
    payload = %{"hello" => "bridge", "n" => 42, "list" => [1, 2, 3]}
    {:ok, %{"result" => r}} = S57.Client.invoke(sock.(), "echo", echo, payload, 5_000)

    check.(
      "S6 bridge round trip over UDS",
      r["echo"] == payload and String.starts_with?(r["inv"] || "", "inv_"),
      r
    )

    # S7: runaway isolate detected and killed; the replacement serves the next request
    out = S57.Watchdog.invoke(proc, "spin", spin, %{}, 200)
    check.("S7 runaway killed by watchdog", match?({:killed, _}, out), out)
    receive do: ({:proc, :down, _} -> :ok)
    S57.Proc.await_ready()
    {:ok, %{"result" => r2}} = S57.Client.invoke(sock.(), "echo", echo, payload, 5_000)
    check.("S7 replacement serves next request", r2["echo"] == payload, r2["echo"])

  "s5" ->
    # deferred: restart time after a cgroup kill (criterion: < 300 ms)
    xs = for _ <- 1..n, do: restart_ms.()
    IO.puts(Jason.encode!(%{s5_restart_ms: S57.stats(xs)}))

  "s6" ->
    # deferred: bridge round trip over UDS. Raise --conc until calls_per_s reaches 25000 (criterion p50 <= 200 us, p99 <= 1500 us)
    c = opts[:conc] || 64
    {:ok, res} = S57.Client.req(sock.(), :get, "/bridge-load?n=#{n}&c=#{c}", [], nil, 600_000)
    IO.puts(Jason.encode!(%{s6_bridge: res}))

  "s7" ->
    # deferred: runaway -> kill (criterion <= 1 s from invoke start) and kill -> replacement ready (p99 <= 300 ms)
    rs =
      for i <- 1..n do
        {:killed, kill_ms} = S57.Watchdog.invoke(proc, "spin#{i}", spin, %{}, 200)
        t0 = System.monotonic_time()
        receive do: ({:proc, :down, _} -> :ok)
        S57.Proc.await_ready()
        {kill_ms, S57.Watchdog.ms(t0)}
      end

    IO.puts(
      Jason.encode!(%{
        s7_kill_ms: S57.stats(Enum.map(rs, &elem(&1, 0))),
        s7_ready_after_kill_ms: S57.stats(Enum.map(rs, &elem(&1, 1)))
      })
    )
end

System.halt(0)
