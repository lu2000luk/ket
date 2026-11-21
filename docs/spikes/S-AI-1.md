# Spike S-AI-1: 10k concurrent streams per node

Roadmap M0 #17, issue OXU-150. Sources: 04 §19 (S-AI-1), 01 §11.1 (P10) and §14.

**Status: harness built and smoke-tested at N = 10 only. No number is published yet.** Owner instruction: no benchmark runs during development; the real run happens at the end of the milestone on the reference node.

## Pass criteria (01 §14)

- At most 64 KB per stream with client TLS terminated at the LB (OD-59).
- TTFT overhead within P10: 1 ms p50 / 5 ms p99, at 10k concurrent streams.
- Fallback: publish the highest concurrency that passes, instead of 10k (owner sign-off, 04 §19).

## Harness (`server/bench/s_ai_1/`)

| Part | What it is |
|---|---|
| Mock provider (`SAI1.Mock`) | Bandit over TLS on 19301 (self-signed ECDSA P-256). Streams OpenAI-style `chat.completion.chunk` SSE, about 150 B per chunk, `--rate` chunks/s (default 10) for `--seconds` (default 60), random start phase per stream. Also listens in plain HTTP on 19303 for the direct baseline. |
| Proxy (`SAI1.Proxy`) | Shaped as 04 §3.3 step 8: Bandit in on plain HTTP 19302, `Finch.stream_while/5` on an HTTP/1 pool out (`count` = schedulers, `size` sized for N + 200), every upstream binary goes to `Plug.Conn.chunk/2` unchanged, response headers go out on the first upstream byte. No scanner, no auth, no routing: those are roadmap #73. |
| Load client (`SAI1.Client`) | Raw `gen_tcp`, N held streams plus sequential fresh-connection TTFT probes. |
| Measurement (`SAI1.Measure`) | `:erlang.memory/0` before and after (after a GC of every process), per-group process memory (`:ssl`, Bandit/ThousandIsland, Finch/NimblePool, other), process and port counts, OS RSS from `/proc/self/statm`. |

The mock and the client run in a **peer VM** (`:peer`), so the measured VM contains only the proxy and its `:ssl` sockets.

## Run

Needs Docker. One command, N as the first argument:

```sh
server/bench/s_ai_1/run.sh 10000                    # full run; extra flags: --rate 10 --seconds 60 --probes 200 --ramp 1000
server/bench/s_ai_1/run.sh 10 --seconds 5 --probes 20 --ramp 100   # smoke
```

`run.sh` calls `scripts/dmix run --no-start bench/s_ai_1/run.exs N ...` with `DMIX_DOCKER_ARGS="--cpus 4 --memory 8g --ulimit nofile=1048576:1048576"`, so it runs in the pinned Linux image limited to 4 CPUs / 8 GB. (`scripts/dmix` got one change: it now splices `$DMIX_DOCKER_ARGS` into its `docker run`.) Ports 19301 to 19303 are used.

OS limits a 10k run needs:

- File descriptors: each stream is about 4 sockets in the container (client, Bandit accept, Finch to mock, mock accept), plus the second probe sockets. `ulimit -n` of at least 65536 in the container; `run.sh` sets 1048576. The Docker daemon/VM limit must allow it.
- Ephemeral ports: client to proxy and proxy to mock are loopback connections to fixed destination ports, so each needs about 10k source ports. The default range (32768 to 60999, about 28k) is enough for one leg each; if a run reports `eaddrnotavail`, widen it with `--sysctl net.ipv4.ip_local_port_range="1024 65535"`.
- `net.core.somaxconn` / listen backlog: the harness asks for 4096; the default 4096 on recent kernels is enough with `--ramp 1000`.
- Memory: the container's 8 GB cap is shared by the proxy VM and the peer VM (mock plus client plus its own `:ssl` server sockets).

## Assumptions

- TLS terminates at the LB (OD-59, P10): client to proxy is plain HTTP. The proxy holds exactly one TLS socket per stream, to the provider, over a reused HTTP/1.1 keep-alive pool (no handshake per request, pools pre-warmed by the 20 warm-up probes).
- Stream profile: 10 chunks/s, about 150 B per chunk, 60 s per stream, so 10k streams is 100k chunks/s (the AI6 rate).
- Upstream cert verification is off (`verify_none`); handshake and record costs are the same as verified TLS, certificate chain parsing is not exercised. The default `:ssl` buffer options are used (no tuning yet).
- The mock answers instantly (0 ms upstream TTFT, no jitter); real provider TTFT and network variance are out of scope (04 §19 risk).
- Everything shares one 4 CPU / 8 GB container, including the load generator and mock, whereas 04 §19 puts the load on a separate machine. This is conservative for CPU and for the memory cap, but the proxy-VM memory numbers are not affected by it.

## How the number will be derived

1. Run `run.sh 10000` and read the proxy-VM line "total BEAM" (bytes/stream) and the OS RSS line. The published memory figure is total BEAM delta per stream with the `:ssl` group shown separately (04 §19 allows "Ket-owned plus documented upstream TLS overhead"), plus total RSS at N.
2. TTFT overhead is `proxy p50/p99 - direct p50/p99` from the interleaved probes taken while all N streams are open. The direct baseline is the plain-HTTP mock listener, so the overhead includes the upstream TLS leg.
3. Repeat 3 times; publish the median run with the date, commit and exact command. The published table keeps "est." until this run exists.
4. Pass = at most 64 KB/stream (Ket-owned) and overhead within 1 ms / 5 ms at N = 10000.

## Fallback

If it fails, bisect N (5000, 2500, ...) with the same command and publish the largest passing N as the per-node concurrency, with owner sign-off. Before downgrading, try `:ssl` buffer tuning (`transport_opts` `recbuf`/`sndbuf`/`buffer`, `hibernate_after`) on the Finch pool and re-run.

## Verified so far

At N = 10 (5 s streams, 20 probes, numbers discarded): the peer VM starts and loads the harness; the TLS mock and the plain mock both serve; all 10 streams establish through the proxy and chunks relay; fresh-connection probes complete both direct and via the proxy; the memory snapshot, group breakdown, RSS and percentile report all print.

## Not verified

- Every number: memory per stream, TTFT overhead, CPU at 100k chunks/s, the OS limits at 10k (the limits above are derived, not tested).
- Whether the group breakdown classifies all Bandit/Finch/`:ssl` processes (unclassified ones land in "other", which is printed).
- That Finch HTTP/1 `stream_while` keeps its read timeout semantics needed for keepalive pings (that is S-AI-2).
