<!-- ket: aliases=guides/self-hosting/profiling.md -->
# Profiling a Ket node and deciding native offloads

Ket moves code to Rust only when a measurement says so (R-17, [01 §11.4](../plan/01-architecture.md#114-native-offload-rule-r-17)).
A path moves to the `ket_native` NIF only when **all** of these hold:

1. it has a budget row and its harness misses it on the reference runner (4 vCPU / 8 GB / NVMe, OD-39), **or** a CPU
   profile at reference load shows it at ≥ 10 % of node CPU;
2. it is a pure function of bounded input (no I/O, no callbacks into the BEAM, no shared state);
3. the Rust version is ≥ 3× faster **including** the NIF call and term construction, in the same harness;
4. the Elixir version stays in `server/test/support` as the differential-test oracle.

Nothing here runs in CI. Run a harness or take a profile only when you are deciding a move, on the reference
runner (`bench/README.md` describes it), with nothing else running.

## 1. The offload harnesses

One Benchee script per candidate, with seeded fixtures (`bench/fixtures/native/fixtures.exs`):

| Candidate | Harness | Decision row | Moves when |
|---|---|---|---|
| GeoIP lookup (`locus`) | `server/bench/native/geoip.exs` | ADR-47 | I5 geo p99 > 3 µs |
| RowBinary encode | `server/bench/native/rowbinary_encode.exs` | ADR-48 | encode ≥ 15 % of edge CPU (I4) |
| murmur3 bucketing | `server/bench/native/murmur3.exs` | ADR-49 | F2 misses and the hash is ≥ 30 % of it |
| CH result decode (≥ 1M rows) | `server/bench/native/ch_result_decode.exs` | ADR-50 | a ≥ 1M-row Q row misses and decode dominates it |
| Git pack index / delta resolve | `server/bench/native/git_pack.exs` | ADR-51 | R18 misses |
| Behavior kernels (already Rust) | `server/bench/native/behavior_kernels.exs` | ADR-52 | B6 is the budget to hold |

Run all of them, or one:

```sh
just bench native                                                  # every server/bench/native/*.exs
cd server && MIX_ENV=test mix run --no-start bench/native/geoip.exs
cd server && MIX_ENV=test mix run --no-start bench/native/geoip.exs quick   # smoke run, numbers meaningless
# Windows (no native server build): MIX_ENV=test scripts/dmix run --no-start bench/native/geoip.exs
```

Each script pins the BEAM to one scheduler (and one dirty CPU scheduler where NIFs run), prints the budget verdict
and writes `{"<scenario>": {"median": ns, "p99": ns}}` to `$KET_BENCH_OUT` (default
`server/tmp/bench/native/<name>.json`). `geoip.exs` takes `KET_BENCH_GEOIP_DB`: the default is the MaxMind test
fixture, whose tree is shallow, so point it at a real DB-IP City Lite file (in the image:
`/var/lib/ket/geoip/dbip-city-lite.mmdb`) for numbers that mean something.

To test a Rust variant (#149), add it to the same harness as a second Benchee job on the same inputs, so condition 3
is measured by one script.

## 2. CPU profile of a node under load (`perf` + flame graph)

The JIT can emit perf maps and frame pointers, so `perf` sees Elixir functions by name.

1. Start the node with `ERL_FLAGS="+JPperf true"` (compose: add it to the service `environment`; plain Docker:
   `docker run -e ERL_FLAGS="+JPperf true" ...`). The BEAM then writes `/tmp/perf-<pid>.map` and keeps frame
   pointers. Expect a few percent overhead; take it off afterwards.
2. Drive reference load, e.g. the I1 rate with `bench/k6` `ingest_packed` from another machine (01 §11.3), and wait
   until throughput is steady.
3. Record on the host (Linux, `perf` from `linux-perf` / `linux-tools`), about 60 s at 99 Hz:

   ```sh
   pid=$(pgrep -f 'beam.smp.*ket' | head -1)
   sudo perf record -F 99 -g -p "$pid" -- sleep 60
   ```

   In a container the map file lives in the container's `/tmp` under the container's pid. Current `perf` finds it
   through `/proc/<pid>/root`; if frames still show as `[unknown]`, copy it out:
   `docker cp ket:/tmp/perf-<container pid>.map /tmp/perf-$pid.map`.
4. Build the flame graph, with [inferno](https://github.com/jonhoo/inferno) (`cargo install inferno`) or Brendan
   Gregg's FlameGraph scripts:

   ```sh
   sudo perf script | inferno-collapse-perf | inferno-flamegraph > ket-cpu.svg
   ```

5. Read it as a share of node CPU: a function that is ≥ 10 % of all samples at reference load satisfies condition 1
   even without a budget miss. Count self time and children, and check the scheduler threads (`1_scheduler`,
   `1_dirty_cpu_sch`) separately: NIF time shows under the dirty CPU threads.

`perf` does not run inside the `scripts/dmix` container on Windows; use a Linux host or WSL2.

## 3. Call counts with `:tprof` (OTP 27+)

`perf` says where the time goes; `:tprof` says how often a function runs at a given rate, which turns a per-call
harness number into node CPU (`calls/s × µs/call`). From a remote shell on the node (`bin/ket remote`, in Docker
`docker exec -it ket /opt/ket/bin/ket remote`), at the I1 rate:

```elixir
:tprof.start(%{type: :call_count})
:tprof.set_pattern(Ket.Flags.Hash, :_, :_)     # keep the pattern narrow: tracing costs CPU on every call
:tprof.enable_trace(:all)
Process.sleep(10_000)
:tprof.disable_trace(:all)
:tprof.collect() |> :tprof.inspect() |> :tprof.format()
:tprof.stop()
```

`call_time` and `call_memory` also exist, but they slow every traced call; use them on the reference runner, not on
a production node. The remote shell is a full trusted console: close it when done.

## 4. NIF calls of the behavior kernels

`Ket.Behavior.Kernels` emits `[:ket, :behavior, :kernel]` for every NIF call with `duration` (native units) and
`work` (multiply-adds), metadata `kernel` and `scheduler`. Any call over 100 ms breaks the chunking rule; the
`behavior_kernels.exs` harness prints the longest call per kernel. `work_per_call` (default 10M, capped at 25M)
sets the chunk size.

## 5. Recording a decision

1. Put the numbers, the runner, the commit and the command in `docs/performance.md` (per release, R-4).
2. Update the candidate's row in [10-decisions Part 1](../plan/10-decisions.md) from "pending measurement" to
   either "moved" (with the gain measured in the same harness) or "no move" (with the measured margin).
3. A move (#149) keeps the Elixir code as the oracle in `server/test/support`, adds StreamData differential tests
   and a fuzz target for every parser, and puts the code in `server/native/ket_native` (RowBinary fusion goes into
   `ket_wire`).
