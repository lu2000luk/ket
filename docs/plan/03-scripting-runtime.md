# 03 — Scripting runtime (workerd + Elixir)

Status: draft v1 · 2026-11-20 · owner of this file: principal engineer (scripting)
Scope: everything that runs script code. That covers the workerd process pool and how Elixir supervises it; how scripts are built (npm via esm.sh), versioned, deployed, canaried and rolled back; the invoke protocol and the bridge; the full hook catalog with its sync and `.background` variants and their failure semantics; the authoritative script API `.d.ts`; durable hooks on Oban; config vars and secrets; app-DB connectors; Elixir hooks; script observability, test and replay; the `ket dev` CLI; resource limits; and perf budgets.
Builds on `01-architecture.md` (§8 contract, §11 budgets, §15 naming) and the owner answers in `10-decisions.md` Part 2 (R-1..R-6, OD-xx), which override anything here. Where this file adds terms, hook ids, env vars or spikes, they are listed in §19 for adding to 01 first.

Trust model (R-1): Ket is self-hosted, one owner per install, and every script author and dashboard member is a trusted admin. The runtime therefore protects the **server** from buggy scripts (CPU, memory and time limits, watchdog, quarantine), keeps **staging and production** apart, and keeps **secrets out of logs**. It does not try to contain a malicious script author. End users of the customer's app stay untrusted: their data reaches scripts only as ctx, with `ctx.user.verified` telling claimed from proven identity.

Normative words: MUST / SHOULD / MAY. **[verify]** = re-check before code depends on it. **[spike Sx]** = gated by a spike (§20).

---

## 0. Decisions at a glance

| # | Decision | Choice | Why |
|---|---|---|---|
| R1 | Runtime | Stock open-source `workerd` (npm `workerd` 1.2026xxxx, pinned in `mise.toml`), OS processes per `scripts` node under `MuonTrap.Daemon` 2.x with cgroup v2 limits. **Default 1 process**, configurable (`KET_WORKERD_PROCS`, OD-74) | fixed stack. MuonTrap 2.0 is cgroup-v2-only, which is what we need |
| R2 | Script code loading | `workerLoader` binding in our host worker. Key `scv_<id>:<sha12>:<env8>`. One V8 isolate per loaded version × env | dynamic loading with no config re-render and no process restart on deploy. The env in the key keeps module globals from carrying staging data into production |
| R3 | Isolate lifecycle | OSS workerd **never evicts idle named workers** (§1). We bound memory ourselves: version-affinity routing + a per-process isolate cap + process recycling | measured from source, not assumed |
| R4 | Elixir → workerd | HTTP/1.1 keep-alive over UDS (`Finch`, `unix_socket:`), JSON body | §4. Boring, debuggable, and fits within P11 |
| R5 | workerd → Elixir (bridge) | HTTP/1.1 over UDS to a Bandit listener (`ip: {:local, path}, port: 0`), JSON, auto-batching in the script API. Each call names its invocation (`ket-invocation`); Elixir looks it up in the in-flight registry, which holds env, grants and limits (§5.3). No token | no maintained Cap'n Proto RPC for Elixir (§5.1). Under R-1 the socket's file permissions are the boundary; the registry catches the real failure mode, a handle used after its invocation ended |
| R6 | Where checks live | Capabilities, per-invocation limits, env scoping and secret handling are enforced in Elixir, not in the script-API shim bundled into the isolate | a script bug (or a misbehaving npm package) can break the shim; it cannot break Elixir |
| R7 | Network | Script `globalOutbound` → host `Egress` entrypoint → bridge `net.fetch` (SSRF guard for loopback/link-local/metadata, secret-ref substitution, limits, secret masking in logs). The host's own `globalOutbound` is a deny-all network | one egress path that can be logged and limited; end-user-supplied URLs cannot reach the metadata service or Ket itself |
| R8 | Registration style | The owner's assignment style (`crash.report = async ctx => …`), optionally wrapped as `hook(opts, fn)`. Every hook is **sync** (awaited) by default; appending `.background` registers the async variant (`crash.report.background = …`, R-5). The manifest is extracted by loading the bundle in the sandbox pool at version creation | keeps the spec's ergonomics and makes hooks statically known for dispatch |
| R9 | Build | `esbuild` binary (Go, no Node) in Elixir at version creation. Bare npm imports resolve through **esm.sh**, any package, pinned at version creation and vendored into the bundle (OD-76). Type-check with the TypeScript 7 native `tsc` binary (Go) as an advisory step | TS 7.0 is stable and native ([announcement](https://devblogs.microsoft.com/typescript/announcing-typescript-7-0/)). Keeps "no Node in production"; the runtime never fetches modules |
| R10 | Deploy model | Immutable versions; per-env deployments with `stable` + optional `canary` (basis points, sticky by user). Rollback = a new deployment of an older version | glossary: "Deployment" |
| R11 | Durability | Durable event hooks (`.background` + `durable: true`) are driven from a **hook WAL consumer on the edge node** (own checkpoint, own retention budget of 2 GiB / 1 h, spill to Oban `insert_all` when over budget, never blocks segment deletion for the batchers); invocations are forwarded to `scripts` nodes. Oban carries retries, spills, `jobs.enqueue`, cron and webhook-in | a 200k ev/s ingest cannot create an Oban row per event |
| R12 | Elixir hooks | **Admin-authored Elixir modules, compiled on the server and loaded dynamically**, no sandbox (OD-08, R-1). Same versions, deployments and hook catalog as JS; each version gets its own module namespace, so stable/canary and staging/production can run different versions | §13 |
| R13 | Secrets | `secrets.ref(name)` returns the valid URL `https://ket-secret.invalid/<name>`; Elixir substitutes it in outbound URL and header values, so the plaintext never sits in JS memory and cannot end up in a log line, error message or ctx capture. `secrets.get(name)` returns plaintext when a script needs it; the bridge then scrubs it from that invocation's logs | the one secret risk left under R-1 is leakage into logs |
| R14 | Capabilities | Each script declares `capabilities({...})` (KV, users, events, connectors, computed, jobs, AI, flags, PII), or `capabilities("all")` for every capability at its widest level (R-26). A deploy that adds capabilities needs a member with `scripts:grant` (the agent gets `confirmation_required`) | least privilege against bugs and agent-written scripts, and a readable "what this script touches" diff at deploy. Not a tenant boundary |
| R15 | App API parity | Every bridge op that is a product feature is also an Op in the registry, so the secret-key REST API, OpenAPI and MCP expose it (§5.4, R-3). Nothing is script-only | ADR-31; the app server can do anything a script can |

---

## 1. Facts (researched 2026-11-20)

- **Config schema** ([workerd.capnp](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/server/workerd.capnp)):
  - Socket and `ExternalServer` addresses accept `"unix:/path/to/socket"` and `"unix-abstract:name"`. This resolves the 01 §8.2 **[verify]**.
  - `Network` takes `allow`/`deny` CIDR lists plus the specials `public`, `private`, `local` and `network`. The default is `["public"]`.
  - `Worker.globalOutbound` defaults to `"internet"`.
  - Workers can declare `tails` and `streamingTails`. The latter is marked "will be deleted, do not depend on this".
  - `Config.tracing.otlp` exports spans per invocation and subrequest. It has no retries and is dropped when its 4096-request queue fills.
  - `HttpOptions.capnpConnectHost` exposes Cap'n Proto RPC (JSRPC) over CONNECT.
  - `workerLoader = (id = "…")` is a binding; bindings that share an id share a cache.
  - There are **no CPU or memory limit fields** for a Worker. A `cluster` section exists but requires `--experimental`; we do not use it.
- **Worker Loader API** ([API reference](https://developers.cloudflare.com/dynamic-workers/api-reference/), [limits](https://developers.cloudflare.com/dynamic-workers/usage/limits/)):
  - `env.LOADER.get(id, cb)` caches by id. `load(code)` does not.
  - `WorkerCode` fields: `{compatibilityDate, compatibilityFlags, mainModule, modules, env, globalOutbound, tails}`, plus `limits: {cpuMs, subRequests}`.
  - `globalOutbound: null` blocks `fetch()` and `connect()`. `globalOutbound` may be a loopback `ctx.exports.X({props})`, and `env` may hold service or loopback bindings.
  - `getEntrypoint(name, {props, limits})` returns an RPC-capable stub.
  - Ids must map to identical content. The callback may run more than once.
- **OSS workerd loader behaviour** (source [`server/server/loader.rs`](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/server/server/loader.rs)):
  - Named dynamic workers live in a `HashMap` and leave it **only when their isolate aborts**. There is no idle or LRU eviction in the open-source server, so memory grows with the number of distinct ids loaded.
  - Hard limits ([`worker-loader.c++`](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/api/worker-loader.c++), [limits test](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/api/tests/worker-loader-limits-test.js)): total module size ≤ 64 MiB, serialized `env` ≤ 1 MiB.
  - `limits` is parsed by the C++ API. I found no use of it in the open-source Rust server (`server/server/*.rs`). Treat **`cpuMs`/`subRequests` as unenforced in self-hosted workerd [verify, spike S2]**.
- **Startup cost**: Cloudflare states a dynamic isolate starts in a few ms with a few MB of memory ([Dynamic Workflows blog](https://blog.cloudflare.com/dynamic-workflows), [InfoWorld](https://www.infoworld.com/article/4149869/cloudflare-launches-dynamic-workers-for-ai-agent-execution.html)). We budget 15 ms p50 / 50 ms p99 including bundle fetch (P12) and measure it in S2.
- **workerd CLI** has `--inspector-addr` ([`cli/args.rs`](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/server/cli/args.rs)), used by `ket dev --inspect`.
- **workerd is not a hardened sandbox** (01 §8.1). In Workers, timers and clocks only advance on I/O, so JS cannot measure its own CPU time. We get CPU from tail events if OSS populates `cpuTime` **[verify S2]**, and otherwise from per-process cgroup `cpu.stat` deltas.
- **MuonTrap 2.0.1** (Oct 2026) supports cgroup v2 only: `cgroup_base:` plus `cgroup: %{memory_max:, memory_oom_group:, cpu_max: {quota_us, period_us}, pids_max:}`, and `MuonTrap.Daemon.statistics/1` returns cgroup stats ([README](https://github.com/fhunleth/muontrap), [CHANGELOG](https://raw.githubusercontent.com/fhunleth/muontrap/main/CHANGELOG.md)).
- **Finch 0.25** has `Finch.build(..., unix_socket: path)` and `http+unix://` pool keys ([docs](https://finch.hexdocs.pm/Finch.html)). **Bandit** binds UDS with `ip: {:local, path}, port: 0` ([docs](https://hexdocs.pm/bandit/1.2.1/Bandit.html)).
- **Oban 2.24.2**:
  - `timeout/1` and `backoff/1` callbacks; `max_attempts` default 20.
  - `{:cancel, _}` and `{:snooze, _}` returns; jobs that exhaust attempts become `discarded`. `Oban.Plugins.Lifeline` is deprecated in favour of `Oban.Lifeline` ([Worker docs](https://oban.hexdocs.pm/Oban.Worker.html)).
- **TypeScript 7.0** is stable (2026-07-08) and npm `typescript@7.0.2` ships per-platform native binaries (`@typescript/typescript-linux-x64` and others). It has **no stable programmatic API until 7.1**, so the browser editor uses the TS 6 JS language service ([InfoQ](https://infoq.com/news/2026/08/typescript-7-released/)).
- **esbuild** 0.28.x is a static binary. The Hex `esbuild` installer is already in Phoenix projects.
- **Turso HTTP**: `POST /v2/pipeline` with `{"requests":[{"type":"execute","stmt":{"sql":…}},{"type":"close"}]}` and a Bearer token ([reference](https://docs.turso.tech/sdk/http/reference)).
- **Discord Execute Webhook**: `content` ≤ 2000 chars, `embeds` ≤ 10, `allowed_mentions`, files as `files[n]` with `payload_json` in multipart, `?wait=` and `?thread_id=` ([docs](https://docs.discord.com/developers/resources/webhook)).
- **Elixir drivers** (all exist): `postgrex`, `myxql`, `redix`, `mongodb_driver` 1.6.4 (Apache-2.0, updated 2026-07) ([hex](https://hex.pm/packages/mongodb_driver)), `ch` (ClickHouse), and Finch for Turso HTTP and generic HTTP.
- **esm.sh** serves any npm package as an ES module at `https://esm.sh/<pkg>@<range>`, redirecting a range to an exact version; `?target=es2024` picks the output syntax and `?bundle` inlines a package's own dependencies. Its output imports further modules by absolute path (`/<pkg>@<ver>/es2024/…`). The server is open source and self-hostable, which covers air-gapped installs ([esm.sh](https://esm.sh)) **[verify query flags and redirect headers against the pinned esm.sh version]**.
- **Elixir releases include the compiler**: `Code.compile_string/2` returns `[{module, beam_binary}]` and `:code.load_binary/3` loads a module at runtime on any node; old code stays callable until purged (two generations per module).

Open questions — none.
Risks
- The OSS loader and `limits` behaviour is read from `main` today. Pin the workerd version and re-verify on every bump (CI test `runtime/test/loader_semantics.test.ts` asserts no-eviction and limit behaviour so a change is noticed).

---

## 2. Feature table

Owner-listed features are unmarked; **[added]** = added for parity (Segment Functions, PostHog CDP/Hog functions, LaunchDarkly/Statsig custom evaluation, Portkey guardrails/routing, Customer.io/Braze webhooks). Tiers are only **v1** and **later** (R-2).

| Feature | Tier | Notes |
|---|---|---|
| JS hooks on self-hosted workerd, loaded dynamically | v1 | §3–4 |
| Script versions, activation, rollback | v1 | §9 |
| Sync (awaited) hooks by default; `.background` async variant on every hook path (R-5) | v1 | §6.2 |
| Durable background hooks (retries, dead letters) | v1 | §10 |
| Owner hooks: `events.event(n).trigger`, `crash.report`, `ai.onRequest.initialPickModel`, `ai.conversation.newMessage` (sync, OD-05) | v1 | §6 |
| `ai.onResponse`, `flags.flag(k).evaluate`, `feedback.submitted` | v1 | the owner named these in the brief/spec features |
| Ket User Store from scripts (`ctx.user.kv` with CAS updater; code name `UserKV`, OD-18) | v1 | owner |
| App-DB connectors: Postgres, Redis/Valkey, MySQL, MongoDB, SQLite/Turso, ClickHouse, generic HTTP | v1 | owner said "Postgres, Redis, etc" |
| Computed data: `computed.set` + app read API | v1 | owner |
| On-demand computed (`computed.value(k).compute`, cached) **[added]** | v1 | read-through |
| `utils.smartDecide` (pickModel / classify / boolean) | v1 | owner. Implemented by the AI plan |
| Config vars (`ctx.config`) and model/client registries | v1 | owner |
| Webhook utils: `discordWebhook` (owner), `slackWebhook`, generic signed `webhook` **[added]** | v1 | |
| npm packages in every authoring path (dashboard, agent, CLI) via esm.sh, pinned per version (OD-76) | v1 | §9.2 |
| Secrets + secret refs (plaintext kept out of JS and logs) **[added]** | v1 | §11 |
| Capability manifest + approval on escalation **[added]** | v1 | §9.4 |
| Typed API (`@ket/script-types`) + generated env types (events, config, models, KV…) **[added]** | v1 | §7, §15 |
| Test harness with fixtures + "replay event `evt_…`" **[added]** | v1 | §14.4 |
| Replay from captured ctx snapshot (exact) **[added]** | v1 | §14.4 |
| Invocation logs, metrics, live tail | v1 | §14 |
| Per-invocation traces (spans for bridge calls) **[added]** | v1 | |
| `ket dev` local runtime with hot reload, typegen, `--remote` bridge | v1 | §15 |
| Shadow mode: run local code against live dev-env traffic **[added]** | v1 | §15 |
| Cron schedules (`schedules.cron`) **[added]** | v1 | |
| `jobs.job(name).run` + `jobs.enqueue` **[added]** | v1 | bridge op exists in 01 |
| User lifecycle hooks: created / identified / merged **[added]** | v1 | PostHog, Segment |
| `users.deleted` (DSR) hook — propagate deletes to app DB **[added]** | v1 | compliance |
| `ai.onRequest.beforeSend` (mutate/block, guardrails) **[added]** | v1 | Portkey guardrails |
| `ai.onRequest.onError` (choose fallback model) **[added]** | v1 | Portkey fallbacks |
| `ai.conversation.started/ended`, `ai.budgetExceeded` **[added]** | v1 | |
| Per-request AI log level and client-abort behaviour from scripts (`ctx.logMode`, `ctx.setAbortBehavior`; OD-55, OD-61) | v1 | 04 §3.6, §12 |
| `ai.satisfactionEstimated` (owner-listed satisfaction estimation) | v1 | |
| `crash.issueCreated`, `crash.regressed` **[added]** | v1 | Sentry alert rules |
| `crash.beforeGroup` (custom fingerprint) **[added]** | v1 | Sentry fingerprint rules |
| `events.transform` (batch transform/drop/enrich before storage) **[added]** | v1 | Segment Functions, PostHog transformations |
| Incoming webhooks `webhooks.incoming(n).receive` (+ Stripe/GitHub/HMAC verify presets) **[added]** | v1 | Segment source functions |
| Custom HTTP endpoints `http.route(...)` under `/c/v1/fn` **[added]** | v1 | |
| `cohorts.cohort(k).entered/left`, `sessions.ended`, `feedback.surveyResponse` **[added]** | v1 | Braze/Customer.io triggers |
| Flags toggled by scripts: per-user override and env-level rollout/enable | v1 | owner ("toggle via scripts"). Env-level needs the flag's `allow_script_control` |
| `ai.complete` from scripts (call a model alias through the proxy) **[added]** | v1 | LLM-in-the-loop automations |
| `ctx.textModelInference` / `ctx.embeddingModelInference`: full OpenAI Chat Completions / embeddings bodies through the proxy, full response objects back (R-29) | v1 | OpenRouter-style direct calls |
| `ai.provider(slug).convertRequest / convertResponse / convertStream / convertError`: the conversion script of a `custom` AI provider (R-8) | v1 | 04 §4.4 |
| AI search hooks, script-registered search engines, tool-call hooks (trigger, processor, handler), benchmark data in pick hooks, pick results with `disableFallbacks`, the `utils.fetch` response cache (R-34, R-35) | v1 | 16 |
| `messaging.beforeSend` hook, custom journey nodes `journeys.node(slug, def).run` (n8n-style ports, replaced the per-journey step hook), script email providers `messaging.provider(slug, def).send/.callback`, transactional `messaging.send` (R-28) | v1 | messaging is v1 (OD-09) |
| `hook({when})` prefilter expression evaluated in Elixir (no invoke if false) **[added]** | v1 | perf: cuts invocations |
| `hook({prefetch})` (KV keys / counters loaded into ctx) **[added]** | v1 | perf: no bridge round trip |
| Canary deployments, sticky by user **[added]** | v1 | |
| Auto-rollback on error-rate/latency regression **[added]** | v1 | |
| Poison-version quarantine (auto-pause after watchdog kills) **[added]** | v1 | protects the server from a looping script |
| Circuit breakers per (deployment, hook) | v1 | 01 §8.3 |
| Per-invocation limits (bridge calls, fetches, connector queries, bytes) and load shedding | v1 | §5.4, §6.3 |
| Git/CI deploy (`ket scripts deploy` with `ket_sat_`) **[added]** | v1 | |
| Git-backed scripts: one repo per project at `/<org>/<project>.git` over smart HTTP, environments as protected `env/<env>` branches (push = deploy, with the env's approval gate), free branches, linked GitHub/Gitea/GitLab remotes (R-18) | v1 | §21 |
| Branch routing: any number of `branch` flags, each scoped to scripts/hooks, route a user's invocations to branch deployments (R-15) | v1 | §21.7, 05 §2.1 |
| `insights.transform(name).run`: capability-free transforms for SQL insights and view tiles (R-20) | v1 | §6.2, 02 §10.9 |
| `behavior.vector`, `policies.policy(k)` API and the `target` / `decide` hooks of behavior policies (R-16) | v1 | §6.2, 05 §8.6 |
| Script templates gallery (crash→Discord, engagement discount, cost guard) **[added]** | v1 | |
| Elixir hooks, admin-authored, compiled and loaded dynamically (OD-08) | v1 | owner's "via elixir and loaded dynamically". §13 |
| Elixir hooks exposing extra JS utils (`utils.ext.*`) **[added]** | v1 | |
| Debugger (`ket dev --inspect`, Chrome DevTools) **[added]** | v1 | |
| App API parity: every bridge feature op is a registry Op on the sk REST API (R-3) | v1 | §5.4 |
| `ai.eval.score` hook | later | 04 §15.3 |

Open questions — none.

Risks
- The hook catalog is wide. Every hook needs a call site in another subsystem (§19). The catalog is data-driven (§6.1), so a hook whose call site slips does not block the others.

---

## 3. Process model and supervision

### 3.1 Supervision tree (role `scripts`)

```
Ket.Scripts.Runtime.Supervisor            (rest_for_one)
├─ Ket.Scripts.Runtime.BundleCache        # local disk cache of bundles (sha256 → file), LRU 2 GiB
├─ KetWeb.Bridge.Listener                 # Bandit on unix:/run/ket/bridge.sock (Plug: KetWeb.Bridge.Router)
├─ Ket.Scripts.Runtime.Inflight           # ETS :ket_inflight  inv_id → {proc, deadline_mono, counters}
├─ Ket.Scripts.Runtime.PoolSup            (one_for_one, one child per pool)
│  ├─ Pool :default   → N × Ket.Scripts.Runtime.Proc   # N = KET_WORKERD_PROCS, default 1
│  └─ Pool :sandbox   → 1 × Proc                       # tests, replay, manifest extraction (a buggy draft cannot stall production hooks)
├─ Ket.Scripts.Runtime.Router             # rendezvous hash + least-loaded; ETS :ket_wd_procs
├─ Ket.Scripts.Runtime.Watchdog           # 100 ms tick
└─ Ket.Scripts.Runtime.Prewarmer          # on deploy:<env_id>, on proc ready
```

`Ket.Scripts.Runtime.Proc` is a GenServer per workerd process. It owns:
- a `MuonTrap.Daemon` child started with `cgroup_base: "ket/wd"` and `cgroup: %{memory_max: KET_WORKERD_MEMORY_MAX, memory_oom_group: true, cpu_max: {200_000, 100_000}, pids_max: 64}`;
- a Finch pool `http+unix:///run/ket/wd-<pool>-<n>.sock` (`size: 256, count: 1`);
- state `{status: :starting | :ready | :draining | :dead, loaded: MapSet<version_key>, inflight: n, started_at, kills: n}`.

| Knob | Default | Env var |
|---|---|---|
| Processes per pool | **1** (OD-74). Any value works; raise it for throughput or a smaller blast radius (§17 gives the per-process numbers) | `KET_WORKERD_PROCS` |
| Memory per process | 1 GiB | `KET_WORKERD_MEMORY_MAX` |
| Max in-flight per process | 256 | `KET_SCRIPTS_MAX_INFLIGHT` |
| Isolate cap per process | 128 loaded versions | `KET_SCRIPTS_MAX_ISOLATES_PER_PROC` |
| Sandbox pool processes | 1 | `KET_SCRIPTS_SANDBOX_PROCS` |
| Mode | `process` (MuonTrap child), `sidecar` (k8s: workerd containers in the same pod, sockets on a shared `emptyDir`), `nocgroup` (fallback with a boot warning) | `KET_WORKERD_MODE` |

Process count: workerd runs its isolates on a single event-loop thread per process **[verify S2]**, so one process uses about one core for JS. A CPU-bound handler blocks every invocation on its process, and the only preemption we have is killing the process. The default of 1 keeps an in-house install small (one process ≈ 60 MB idle, R14); operators who run many hooks or want a looping script to take out only part of the traffic raise `KET_WORKERD_PROCS`. Everything below (routing, recycling, prewarm) works with N = 1; with N = 1 a recycle briefly runs 2 processes.

### 3.2 capnp config (rendered from `runtime/capnp/ket.capnp.eex`)

```capnp
using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    ( name = "host",
      worker = (
        modules = [ (name = "host.js", esModule = embed "host.js") ],   # runtime/host build output
        compatibilityDate = "<%= @compat_date %>",                     # pinned per Ket release
        compatibilityFlags = ["nodejs_compat"],
        bindings = [
          (name = "LOADER",     workerLoader = (id = "tenants")),
          (name = "KET_BRIDGE", service = "bridge"),
          (name = "PROC",       json = "<%= @proc_json %>")            # {"pool":"default","n":3,"boot":"<nonce>"}
        ],
        globalOutbound = "deny-all",
        tails = ["host"]                                               # host's own `tail()` entrypoint (per-version tails set in WorkerCode)
      )
    ),
    ( name = "bridge",   external = ( address = "unix:/run/ket/bridge.sock", http = () ) ),
    ( name = "deny-all", network  = ( allow = [], deny = ["0.0.0.0/0", "::/0"] ) )  # [verify] empty allow = deny all
  ],
  sockets = [
    ( name = "invoke", address = "unix:/run/ket/wd-<%= @pool %>-<%= @n %>.sock", http = (), service = "host" )
  ],
  logging = ( structuredLogging = true )
);
```

The process is started as `workerd serve /run/ket/wd-<pool>-<n>.capnp --experimental=false` as the unprivileged uid `ket-wd`, cwd `/var/empty`, with a read-only root FS. The config file is mode 0640 `ket:ket-wd`. There are no `disk` services and no `unsafeEval` binding.

### 3.3 Routing: version affinity

- `Ket.Scripts.Runtime.Router.pick(pool, version_key)`:
  1. Rank the pool's `:ready` processes by rendezvous hash `:erlang.phash2({version_key, proc_id})`. Take the top two.
  2. Choose the one with fewer in-flight invocations (power of two choices).
  3. If both are at `max_inflight`, try the third. If that is also full, the call is **rejected** with `status: rejected`, and the hook class's fail mode applies.
- Effect: a version loads on about 2 processes, not all N. Per-process isolate count ≈ `2 × active_versions / N`.
- **Recycle** a process when `loaded > max_isolates`, or RSS > 80 % of `memory.max` (MuonTrap statistics), or its uptime exceeds 24 h:
  1. Spawn the replacement first. Readiness = `GET /health` returns `{boot}` matching the rendered nonce.
  2. Mark the old process `:draining` (no new picks).
  3. Wait for in-flight work to finish or for the max deadline (30 s).
  4. Stop it with SIGTERM, then SIGKILL after 2 s.
- **Prewarm**:
  - On `deploy:<env_id>`: for each new `version_key`, POST `/prewarm` to its top-2 processes. Deploy is "ready" when all are warm (bounded at 5 s).
  - On process ready: prewarm the 32 hottest versions previously routed to it (rates tracked in ETS).
  - With request script grouping (R-36, 17 §7–§8) a request's chain is picked by chain id instead of version key, and prewarm works per learned chain: at request arrival (headers time), on deploy (learned chains remapped to the new versions) and on process ready (the 32 hottest chains), within `KET_SCRIPTS_PREWARM_MAX_ISOLATES`.

### 3.4 Watchdog and kill/restart

- Every 100 ms, scan `:ket_inflight` for invocations past `deadline + 100 ms`.
- For each process with overdue invocations, `GET /health` with a 500 ms timeout. It is served on the host event loop, so a CPU-looping isolate blocks it.
- If the health check fails:
  1. `MuonTrap.Daemon` stop → cgroup kill.
  2. All in-flight invocations on that process fail with `status: killed`.
  3. Each in-flight `version_key` gets a suspicion point.
  4. Restart with exponential backoff (0, 100 ms, 1 s, 5 s cap).
- **Quarantine**: a version with ≥ 3 suspicion points in 10 min has its deployments auto-paused in that env, using actor `system`. This writes an audit row and an alert (`$script_quarantined` internal event). The canary/stable fallback then applies (§9.5). A suspicious version can be checked by replaying the suspects one by one in the sandbox pool (`Ket.Scripts.Jobs.Diagnose`).
- Budget: kill → new process ready p99 300 ms (S5). The router stops picking the dead process within 1 ms of the kill.

Open questions — none.

Risks
- One CPU-bound handler stalls up to `max_inflight` other invocations for ≤ deadline + 600 ms before the kill. With the default of 1 process that is every script invocation on the node for that window. Mitigations: quarantine after 3 kills, `cpu_max` limiting the damage to the rest of the node, and `KET_WORKERD_PROCS` > 1 for installs where that window matters.
- If `deny = ["0.0.0.0/0","::/0"]` with `allow = []` is not accepted, use `globalOutbound = "bridge"` for the host (any stray fetch lands at Elixir and is rejected). The S2 test covers this.

---

## 4. Invoke protocol (Elixir → workerd) and the code inside the process

### 4.1 Request and response

`POST http://wd/invoke` over the process's UDS (Finch). This is additive to 01 §8.3.

```
Headers
  ket-invocation:   inv_01jd…                     # TypeID
  ket-deadline-ms:  50                            # relative; host converts to absolute on receipt
  ket-version-key:  scv_01jd…:3fa9c0d2e1b4:9c1e22ab  # 12 hex of bundle sha256 : 8 hex of env id
  ket-hook:         ai.onRequest.initialPickModel   # or e.g. crash.report.background, events.trigger.background:signup
  x-request-id:     <propagated>
Body (application/json, ≤ 256 KB; larger ctx fields are lazy via the bridge)
{
  "v": 1,
  "env": "env_…",
  "ctx": { … hook-specific snapshot, schema in packages/script-types/ctx/*.schema.json … },
  "config": { "v": 42, "vars": {…}, "models": [ModelRef…], "clients": ["server","web"] }   // full form
         |  { "v": 42 }                                                                    // ref form (§4.3)
}
Response 200
{
  "result":  <JSON | null>,                     # hook return value (validated by Elixir per hook)
  "effects": [ {"t":"crash.set_priority","v":5}, … ],   # ≤ 100
  "logs":    [ {"ts":…, "lvl":"info", "msg":"…", "attrs":{…}} ],  # ≤ 256 lines / 64 KB, then truncated marker
  "cpu_ms":  1.4 | null,
  "bridge":  { "calls": 3, "us": 610 },
  "pending": 0                                  # floating bridge promises still running under waitUntil (§4.4)
}
Response 200 with error (handler threw): { "error": {"name","message","stack"}, "effects": [...applied-before-throw: discarded], "logs": [...] }
Non-200: host failure (load error = 422 {"error":{"name":"LoadError"}}, overloaded = 503)
```

Effects are a closed set per hook (§6.2). Unknown or forbidden effects → invocation `error`, `effect_rejected`.

### 4.2 Host worker (`runtime/host/src/index.ts`, ~300 LOC)

```ts nocheck
import { WorkerEntrypoint } from "cloudflare:workers";

// inv → {scv, env}. Only used to attribute plain global fetch() calls to an invocation (Egress).
const inflight = new Map<string, { env: string; scv: string; startedAt: number }>();

/** Loopback given to script code as env.KET. The shim passes the invocation id it was invoked with; Elixir is the authority (§5.3). */
export class Bridge extends WorkerEntrypoint<Env> {
  call(inv: string, op: string, args: unknown) { return post(this.env, `/bridge/v1/${op}`, inv, args); }
  batch(inv: string, ops: { op: string; args: unknown }[]) { return post(this.env, "/bridge/v1/batch", inv, { ops }); }
}
export class Egress extends WorkerEntrypoint<Env, { scv: string; envId: string }> {
  // Script globalOutbound (plain-URL fetch, including fetches made by npm packages; utils.fetch goes through Bridge → net.fetch).
  // Attributed to the oldest in-flight invocation of the same (scv, env); they all carry the same grants and limits class.
  async fetch(req: Request) {
    const inv = oldestInflight(this.ctx.props.scv, this.ctx.props.envId);
    if (!inv) return new Response("no invocation in flight", { status: 403 });
    const h = new Headers(req.headers); h.set("ket-target-url", req.url); h.set("ket-invocation", inv);
    return this.env.KET_BRIDGE.fetch("http://bridge/bridge/v1/net.fetch", { method: req.method, headers: h, body: req.body });
  }
}
export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext) {
    const url = new URL(req.url);
    if (url.pathname === "/health") return Response.json({ boot: env.PROC.boot, isolates: loaded.size });
    const key = req.headers.get("ket-version-key")!;           // scv_<id>:<sha12>:<env8> — one isolate per version × env
    const worker = env.LOADER.get(key, () => loadCode(env, ctx, key));   // bundle via bridge GET /bridge/v1/bundle/<key>
    loaded.add(key);
    if (url.pathname === "/prewarm") { await worker.getEntrypoint().ping(); return new Response(null, { status: 204 }); }
    if (url.pathname === "/manifest") return Response.json(await worker.getEntrypoint().manifest());
    const inv = req.headers.get("ket-invocation")!, deadline = Date.now() + Number(req.headers.get("ket-deadline-ms"));
    inflight.set(inv, { env: keyEnv(key), scv: keyScv(key), startedAt: Date.now() });
    const body = await req.json();
    try {
      const out = await withDeadline(worker.getEntrypoint().invoke({ hook: req.headers.get("ket-hook"), inv, deadline, ...body }), deadline);
      const tail = out.pendingPromise ? out.pendingPromise.then((t) => reportTail(env, t)) : Promise.resolve();
      ctx.waitUntil(tail.finally(() => setTimeout(() => inflight.delete(inv), 0)));   // §4.4
      return Response.json(out.response);
    } catch (e) { inflight.delete(inv); throw e; }
  },
};
// loadCode returns { compatibilityDate, compatibilityFlags:["nodejs_compat"], mainModule:"__ket_main.js", modules,
//   env: { KET: ctx.exports.Bridge() },
//   globalOutbound: ctx.exports.Egress({props: {scv, envId}}),
//   tails: [ctx.exports.Tail({props})], limits: { cpuMs: 500, subRequests: 100 } /* advisory in OSS [verify] */ }
```

Invocation binding (what it protects against: bugs and env crossover, not a hostile author, R-1):
- The shim gets the invocation id in the `invoke` arguments and sends it with every bridge call. Elixir resolves it in `:ket_inflight` (§5.3); the entry decides env, grants and limits. Nothing in the isolate can widen them.
- A handle kept in a module global and used after its invocation ended fails with `forbidden_capability:invocation_ended`, because Elixir dropped `inv` from `:ket_inflight` (deadline + 5 s tail). That turns a whole class of "works in tests, writes to the wrong user later" bugs into a loud error.
- The loader key includes the env (`:<env8>`), so module globals never carry staging state into production. Ops that act on a user always take the user explicitly; there is no implicit "current user" a stale handle could reuse.
- **[spike S2]** verifies `ctx.exports` loopback bindings (with and without `props`) inside `workerLoader` isolates on OSS workerd. Fallback: a `service` binding to the external `bridge` service in the script's `env`, with the shim setting `ket-invocation` itself.
- Test `runtime/test/bridge/stale_invocation_test.ts`: a script stores its invocation id in a global; a later invocation (same env, after the first completed) reuses it → `forbidden_capability:invocation_ended`.

### 4.3 Config by reference

- Elixir keeps ETS `:ket_wd_cfg_sent` with keys `{proc_id, env_id, config_v}`.
- The first invocation per process/env/version sends the full `config`; later ones send `{"v":42}`.
- The in-isolate shim caches by `(env, v)`. On a ref miss (isolate re-created), it calls bridge `config.get`.
- A process restart clears that process's rows.
- This keeps the invoke body ≈ ctx size (typically 1–4 KB).
- **As built (Milestone B, #53).** The dispatcher passes the env's `Ket.ConfigVars.snapshot/1` to `Ket.Scripts.Runtime.invoke/4` (`:config`); after picking the process, the runtime sends it in full when `:ket_wd_cfg_sent` `{{pool, n}, env_id} => {boot, v}` does not match, else `{"v": v}`. Keying on the process's boot id makes a restart send the full form again without clearing rows. Without a snapshot (app DB unreachable) the body has no `config` and the shim's `config.get` reports the failure. `config.get` answers the current snapshot whatever `v` was asked for.

### 4.4 The script-API shim inside the script isolate

- `__ket_main.js` is generated at build. It imports `@ket/script-runtime@<api_version>` (bundled, version-pinned), then the user's entry module. Module evaluation runs the assignments, which fill an in-isolate registry.
- Hook properties are accessors. The setter registers the handler for the sync hook id; the getter returns a slot object whose `background` setter registers the `.background` id. So `crash.report = f` followed by `crash.report.background = g` registers both (typed in §7 as `HookPoint`).
- It exports `default class extends WorkerEntrypoint { ping(); manifest(); invoke(req) }`.
- `invoke`:
  1. Build the `ctx` object from the snapshot. Lazy getters call the bridge (e.g. `ctx.crash.attachments[i].read()`, `ctx.conversation.messages()`).
  2. Call the handler.
  3. Collect effects recorded by `ctx.set*` calls.
  4. Return.
- **Floating promises**: every bridge call is tracked. The owner's examples do not `await` `kv.set`, `events.trigger` or `discordWebhook`, so un-awaited work must still happen.
  - Sync hooks: the result returns as soon as the handler resolves. Pending bridge calls continue under the host's `ctx.waitUntil` for up to the background budget (5 s), and their logs/errors arrive via `invocation.complete`.
  - `.background` and durable hooks: the shim awaits `Promise.allSettled(pending)` before responding, bounded by the deadline.
- **Auto-batching**: bridge calls issued in the same microtask turn are coalesced into one `batch` call (DataLoader pattern, `queueMicrotask`). `Promise.all([kv.get(a), kv.get(b), db.query(q)])` = one UDS round trip.
- **Globals persist** across invocations of the same version and env on the same process. The loader key is `scv_<id>:<sha12>:<env8>`, so state never crosses envs. Cost: isolates × envs that run the version (typically 2–3); the per-process isolate cap (R3) counts them. Documented as "cache only immutable data in globals".

Open questions — none.

Risks
- A sync hook's floating writes can fail after the caller has moved on. They are logged with `status: ok, tail_error`. Authors who need certainty `await`.

---

## 5. The bridge (workerd → Elixir)

### 5.1 Transport decision

| Option | Latency (est.) | Cost | Verdict |
|---|---|---|---|
| HTTP/1.1 keep-alive over UDS, JSON | ~100–250 µs per call (S6 measures) | Bandit + Plug, zero new tech | **chosen** |
| Cap'n Proto RPC (`capnpConnectHost`) | lower, multiplexed | no maintained Elixir capnp-rpc implementation, so we would write and maintain one | rejected |
| One multiplexed WebSocket per process (frames `{id, op, args}`) | ~40–80 µs | custom framing, head-of-line on one socket | **fallback** if S6 misses P13 |

Bridge requests are served on the node that invoked. Ops whose state lives elsewhere (user KV owner shard) use `Ket.Cluster.call` with the remaining deadline.

### 5.2 Request format

```
POST /bridge/v1/<op>          (or /bridge/v1/batch)
ket-invocation: inv_…   (from the shim via the host Bridge/Egress entrypoint)   x-request-id: …
body: {"args": {...}}         batch: {"ops":[{"op":"user.kv.get","args":{...}}, …]}  (≤ 32 ops)
200: {"ok":true,"data":…}     batch: {"results":[{"ok":true,"data":…} | {"ok":false,"error":{"code","message"}}]}
4xx/5xx: application/problem+json with code ∈ {forbidden_capability, deadline_exceeded, rate_limited, invalid_input,
         not_found, conflict, connector_error, upstream_error, quota_exceeded, unavailable}
```

`KetWeb.Bridge.Router` is a plain `Plug.Router`, with no Phoenix pipeline.

### 5.3 In-flight registry (`:ket_inflight`) — the bridge's only authority

Elixir inserts one entry per invocation before it calls `/invoke`, on the node that invokes:

```
inv_id → %{env_id, scv_id, dpl_id | nil (tests/replay), hook_index (Ket.Scripts.HookCatalog), variant: :sync | :background | :durable,
           ops: bitmask over §5.4 "#" (deployment grants ∩ the hook variant's allowlist), grants: {:script_grants, dpl_id} ETS ref,
           expires_at_mono (deadline + 5 s tail), depth (events.trigger chain, max 3), flags: [:dry_run, :sandbox, :pii_allowed],
           counters: {bridge_calls, fetches, appdb_calls, bytes_in}}
```

- Check per bridge call (≈ 2 µs in total):
  1. `ket-invocation` lookup; missing or past `expires_at_mono` → `forbidden_capability:invocation_ended`;
  2. op bit check;
  3. fine-grained grant check (connector name and mode) against `{:script_grants, dpl_id}` from the deployment snapshot;
  4. per-invocation limits (table below), incremented in place with `:ets.update_counter`.
- There is no HMAC token (R-1). The bridge socket is mode 0660 `ket:ket-wd`, so only Ket and its workerd processes reach it, and `inv_…` ids are UUIDv7 with 74 random bits. The registry exists to stop bugs: a stale handle, a sync hook calling an op it is not allowed to (§9.4), a runaway loop of bridge calls.
- Bridge ops are served on the node that invoked, so the registry is node-local; ops whose state lives elsewhere use `Ket.Cluster.call` with the remaining deadline (§5.1).

### 5.4 Ops

"App API" is the registry Op (ADR-31) that gives a secret-key caller the same feature with the same validation, audit and implementation (R-3). Ops marked "—" are runtime plumbing, not features: the app has its own network, config, logs and bundles. Data that scripts get on ctx is also on the API: `ctx.spending` / `ctx.user.spending` via `ai.spend.current` (04 §10.1), `ctx.user` via `users.get`, `ctx.config` via `config_vars.list`, model aliases via the AI alias Ops (04 §18).

| # | Op | Args → Data | Capability | Budget (Elixir side) | App API |
|---|---|---|---|---|---|
| 0 | `config.get` | `{v}` → `{v, vars, models, clients}` | always | ETS, 20 µs | — (`config_vars.list`) |
| 1 | `user.kv.get` | `{user, keys[]}` → `{values:{k:{v,ver}}}` | `kv:read` | P14 2 ms | `users.kv_get` |
| 2 | `user.kv.cas` | `{user, key, expect_ver|null, value|null(delete), ttl_ms?, idem?}` → `{ok, ver, current?, replayed?}`. `idem` = `<inv.idempotencyKey>:<call seq>`; the owner keeps the last 64 idem keys per user (24 h) and returns the original result for a repeat. Keys starting with `$` → `invalid_input:reserved_key` | `kv:write` | P14 | `users.kv_set` (`expect_ver`, `idempotency-key` header) |
| 3 | `user.kv.incr` | `{user, key, by, idem?}` → `{value, ver}` (same idem and reserved-key rules) | `kv:write` | P14 | `users.kv_incr` |
| 4 | `users.get` | `{ref}` → user snapshot or null | `users:read` | shard cache, 5 ms deadline | `users.get` |
| 5 | `users.set_props` | `{user, set?, set_once?, unset?}` → `{}` | `users:write` | ingest append | `users.set_properties` |
| 6 | `users.event_count` | `{user, name, since_ms?}` → `{count}` | `users:read` | shard counter, CH on miss | `users.event_count` |
| 7 | `events.trigger` | `{name, user?, props?, data?, id, ts}` → `{id}` | `events:trigger` (+ names allowlist) | ingest `append_server/2` | server-key ingest (02 §11) |
| 8 | `appdb.query` | `{connector, kind_op, payload, timeout_ms?, max_rows?, cache_ttl_ms?}` → kind result | `appdb:<name>:read|write` | §12 | `connectors.query` (MCP/agent off by default, OD-70) |
| 9 | `net.fetch` | raw HTTP pass-through (§5.5) | always | `Ket.Egress` | — |
| 10 | `computed.set/get/delete` | `{key, user?, value?, ttl_ms?, public?}` | `computed:write` / `computed:read` | `Ket.Computed` | `computed.set/get/delete` |
| 11 | `jobs.enqueue` | `{name, args, delay_ms?, run_at?, unique_key?, max_attempts?}` → `{id: job_…}` | `jobs:enqueue` | Oban insert | `jobs.enqueue` |
| 12 | `ai.smart_decide` | `{mode, candidates|labels|question, input?, instructions?, timeout_ms?, cache_ttl_ms?}` → `{choice|null, reason?}` (`null` on timeout) | `ai:decide` | `Ket.AI.Decide.run/2` (04 §7.5) | `ai.smart_decide` |
| 13 | `ai.complete` | `{model_alias, messages, params}` → `{text, usage}` | `ai:complete` | AI proxy internal path; a thin wrapper over #27 | the AI proxy itself (`/ai/*` with sk) |
| 14 | `secrets.get` | `{name}` → `{value}` | always; value scrubbed from the invocation's logs (§11) | Vault decrypt, cached 60 s | `secrets.reveal` (`secrets:reveal`, audited) |
| 15 | `flags.evaluate` | `{key, user}` → `{value, reason}` | `flags:read` | `Ket.Flags.Eval` | flag evaluation API (05) |
| 16 | `flags.override` | `{key, user, variant|null, ttl_ms?}` | `flags:override` | only writer of the reserved `$flags.` KV namespace | `flags.set_user_override` / `flags.clear_user_override` |
| 17 | `flags.set_state` | `{key, enabled?, rollout?:{rule_id?, percent}, comment}` | `flags:write` | Op `flags.update` as actor `:script`, audited, confirm-gated in production; flag needs `allow_script_control` | `flags.update` |
| 18 | `log.flush` | `{lines}` | always | async CH append | — |
| 19 | `bundle.get` | host only: `GET /bridge/v1/bundle/<key>` | host only | BundleCache, disk read | — |
| 20 | `invocation.complete` | host only: tail logs, late errors, cpu | host only | CH append | — |
| 21 | `offers.grant` | `{user, key, value, ttl_ms?, replace?, idem?}` → `{status}` | `offers:write` | `Ket.Offers.grant/3` validates against the offer definition; only writer of `$offer.` | `offers.grant` |
| 22 | `offers.revoke` | `{user, key}` | `offers:write` | same | `offers.revoke` |
| 23 | `journeys.enroll` | `{journey, user, vars?}` → `{status}` | `journeys` (→ `messaging:send`, R-28) | `Ket.Messaging.Journeys.enroll/3` | `journeys.enroll` |
| 24 | `users.get_props` | `{user}` → `{props}` | `users:read` | late props load when prefetch missed | `users.get` |
| 25 | `users.in_cohort` | `{user, cohort}` → `{member}` | `users:read` | cohort membership bitmap in the shard | `users.get` (`cohorts` field) |
| 26 | `ai.prompts.get` **[added]** | `{prompt, label?, version?, variables?}` → `{type, version, version_id, content, model, messages}` | `ai:prompts` | Op `ai_prompts.render` as the script actor | `ai_prompts.render` |
| 27 | `messages.send` **[added, R-28]** | `{template, user, channel?, vars?, event?, locale?, idem}` → `{delivery_id, status, reason?, replayed}`; `idem` defaults to `<inv.idempotencyKey>:<call seq>` | `messaging` (→ `messaging:send`) | Op `messages.send` as the script actor (05 §11.3.1): validates `vars`, queues the delivery job and returns; a write for the R-27 read-only bridge; denied in `messaging.beforeSend` and `messaging.provider.*` (loop) | `messages.send` |
| 28 | `ai.inference` **[added, R-29]** | `{kind: "chat"\|"embeddings", model, body, timeout_ms?}` → the OpenAI response object plus `ket` meta | `ai:complete` | `Ket.AI.Internal.infer/3` with `origin: script` (04 §16.1); denied in `ai.provider.*` hooks (recursion) | the AI proxy itself (`/ai/v1/chat/completions`, `/ai/v1/embeddings` with sk) |

The `#` numbers are internal (they index the `ops` bitmask, §5.3) and can be renumbered freely between releases.

**As built (Milestone C, #67).** `flags.set_state` runs the registered Op `flags.set_state` (`POST /api/v1/environments/:env_id/flags/:key/state`, also MCP; the API form with the same comment) as the script actor: `enabled` and/or `rollout {rule_id?, percent 0..100}` (stored as `round(percent × 1000)` of 100000) in one state version whose `flag_revisions.comment` and audit entry (`actor_kind=script`, `on_behalf_of` = deployer) keep `comment` (required, ≤ 1000 chars). Without `rule_id` the rollout goes to the only rule with a `split`, else to a splitting default serve; `rule_id: "$default"` names the default serve; a fixed-`serve` rule becomes a rollout of its variant. A patch that changes nothing writes no version. A script is refused (`forbidden_capability`, `details.reason`) when the flag lacks `allow_script_control` (`script_control_disabled`) or the environment's `settings.require_approval` lists `flags:write` (`approval_required`; shortcut until flag approval requests exist); a `branch` flag also needs `scripts:deploy`. **[added]** `flags.get_override` `{key, user}` → `{override: {variant, expiresAt} | null}` (`flags:read`) backs `ctx.user.flags.get`, so the whole `UserFlags` API needs only the `flags` capability.

Per-invocation limits, enforced in `:ket_inflight` counters. They exist so a buggy loop cannot flood the node or a customer DB:

| | sync | `.background` | durable |
|---|---|---|---|
| bridge calls | 10 (request-path hooks) / 100 (other sync hooks) | 100 | 1000 |
| `net.fetch` calls | 1 / 10 | 10 | 100 |
| `appdb.query` calls | 2 / 20 | 20 | 200 |
| response bytes in | 1 MB / 8 MB | 8 MB | 32 MB |

"Request-path" = the hooks an app or end-user request waits on (`ai.onRequest.*`, `ai.provider.*`, `ai.conversation.newMessage`, `ai.conversation.started`, `ai.onResponse`, `flags.evaluate:*`, `computed.compute:*`, `http.route:*`, `crash.beforeGroup`, `events.transform`, `messaging.beforeSend`). Over the limit → `quota_exceeded`.

**[added] (#413, 21 §10)** `ket_peers.info`, `ket_peers.op`, `ket_peers.sql` (capability `ketPeers`, checked per peer; an Op of the peer that is not a read needs `write`) and `obs.query`, `obs.sources`, `obs.logql`, `obs.traceql` (capability `obs`, which also grants `obs.promql`). Calls of a peer count as connector queries.

**[added]** Read Ops are also bridge ops under their own names, run through the Op registry as the invocation's script actor (scope id forced to the invocation's): `events.tail` (`events:read`), `groups.get`, `groups.list_types` (`users:read`), `cohorts.list`, `cohorts.get`, `cohorts.members` (`cohorts:read`), `insights.query` (`insights:read`), `sql.query` (`sql:read`), `computed.list` (`computed:read`), `flags.get`, `flags.list` (`flags:read`). `users.set_props` appends a `$set` event and `events.trigger` an event through the server-key ingest path (`Ket.Ingest.append_server/3`: per-event limits, consent, WAL, post-ack fan-out) on an edge node; a triggered event carries `$source: "script"`, `$script`, `$script_depth`, `$script_chain` (the `script|hook` pairs of its chain) and `$script_data` (the next hook's `ctx.data`). `users.in_cohort` is a `cohort_members` point read; the cohort is a `coh_` id or its name. `net.fetch` substitutes secret refs and computes `sign` since #48 (§5.5, §11). The in-flight context carries the hook id, the variant's op allowlist (request-path sync hooks lack `flags.set_state`, §9.4) and the variant's limits; `net.fetch` and `appdb.query` have their own counters, and every byte the bridge returns counts against "response bytes in".

### 5.5 `net.fetch` (egress)

- Two entry paths reach `POST /bridge/v1/net.fetch`:
  - `utils.fetch` and the webhook helpers send `{"url_ref": "<url or secret ref>", "method", "headers", "body_b64" | streamed body}` through the `Bridge` loopback (no global `fetch()`, so a secret-ref URL never has to be a reachable URL inside the isolate).
  - Global `fetch(url)` (including fetches made inside npm packages) goes through the host `Egress` entrypoint, which forwards method, headers and the streamed body with `ket-target-url`. A secret ref is a valid URL (`https://ket-secret.invalid/<name>`), so `fetch(secrets.ref(…))` also parses and arrives here; `.invalid` never resolves, so the substitution below is the only way it can be sent.
- `Ket.Scripts.Bridge.NetFetch` (order is normative):
  1. **Secret-ref substitution**: replace every `https://ket-secret.invalid/<name>` token in the URL (prefix position: `ref + "/path"` → `<secret>/path`) and in header values with that env's current secret value. Unknown name → `not_found:secret`. Any project secret may be referenced; there is no per-secret grant (R-1). Staging gets staging values because values are per env (§11).
  2. Parse the **final** URL. Allow `https`; `http` only when `KET_SCRIPTS_ALLOW_HTTP=true` (in-house installs that call internal plain-HTTP services set it).
  3. Resolve DNS → address guard (`Ket.Egress`, 01 §13): always block loopback, link-local and cloud metadata IPs (169.254.169.254, fd00:ec2::254), so a URL taken from end-user data cannot reach Ket itself or the metadata service. Private ranges (RFC 1918, ULA, CGNAT) are **allowed by default**, like connectors (OD-29); the project setting `scripts.block_private_network` turns that off. Pin the resolved IP for the connection, so there is no DNS-rebinding window.
  4. Send with Finch via the `Ket.Egress` pool. Timeout = min(remaining deadline, 10 s). Response cap 8 MB, streamed back.
  5. Add `Idempotency-Key: <inv idempotency key>:<seq>` on non-GET requests from durable invocations, unless the script sets one.
  6. Telemetry and per-env egress counters. Optionally write `$script_fetch` debug rows when tracing is on. Logs, traces and error messages record the URL and headers with every substituted secret re-masked (`https://ket-secret.invalid/<name>`).
- There is no host allowlist: under R-1 a script may call any host. What remains is what protects the server and the logs.
- **Response cache (R-35, 16 §15).** `utils.fetch(url, {cache})` caches responses per env and script (or project-wide with `shared`): `ttl` mode, or `"http"` mode following RFC 9111 (Cache-Control, Expires, ETag/Last-Modified revalidation, Vary, Age), at most 7 days and 1 MiB per entry, GET/HEAD unless an explicit `key`, off unless `cache` is set. The store is shared with the R-27 hook output cache; hits show as `ket-cache` on the response and in invocation logs and spans. The global `fetch()` keeps standard semantics.
- Webhook helpers (`discordWebhook`, `slackWebhook`, `webhook`) are pure JS in the shim that build the request (multipart for Discord `files`; Slack `attachments` are `KetFile`s sent through Slack's external file-upload API with the message's `botToken`, R-13) and call the `net.fetch` bridge op with `url_ref`. `utils.webhook({sign})` adds Standard Webhooks headers, computed in Elixir from the named secret (the secret never enters JS).
- Contract test: owner example 3 verbatim (§8) against real workerd and a mock Discord.
- **As built (Milestone B, #48).**
  - Egress policy per project (`projects.settings.scripts`, Ops `script_egress.get` / `script_egress.update`, `scripts:admin`, risk egress): `block_private_network` (default false, OD-29), `allow_hosts` (empty = any host; when set, only matching targets, and a matching target may be private: the per-target override of 01 §13) and `deny_hosts` (checked first). Entries are a host, `*.domain`, an IP or a CIDR, at most 200 per list; cached 10 s per node and cleared on change over PubSub. This is the "allowlist" ADR-22 and 07 §2.1 mention; it is empty by default, so R-1's "any host" stays the default.
  - Redirects are followed in Elixir (`redirect`: `follow` default, `manual`, `error`; at most 10 hops), each hop through the scheme check, the policy and the address guard again. 303 (and 301/302 after POST) continue as GET without a body; a hop to another origin drops `authorization`, `cookie`, `proxy-authorization` and every header that carried a secret ref. The shim's global `fetch()` sends `redirect: "manual"` to workerd plus its own mode in `ket-redirect`, so workerd never follows on its own.
  - Size: the body cap is `min(max_bytes, 8 MiB, the invocation's remaining response bytes)`; a larger body is `quota_exceeded` (reason `response_too_large`), never truncated. One deadline covers every hop.
  - `sign: {secret, id?}` adds `webhook-id`, `webhook-timestamp`, `webhook-signature` (same scheme as outbound webhooks; `id` defaults to the Idempotency-Key, else random). The JSON reply adds `url` (final URL) and `redirected`. The URL, response headers and error messages a script gets back carry the secret ref again instead of a substituted value, so plaintext never enters JS through `net.fetch`.
  - Refusals are `forbidden_capability` with `details.reason` `egress_denied`, `egress_not_allowed` or `egress_blocked`; an unknown secret name is `not_found` with reason `secret`. `KET_SCRIPTS_ALLOW_HTTP` is now parsed by `Ket.Config`.
  - Review fixes (Milestone B): a URL ref is substituted only in prefix position (the URL starts with the ref); a ref later in the URL (query, path, fragment) is sent as it is and never looked up, because URLs often embed end-user input. Never build a URL by embedding unescaped end-user input before a secret. Response bodies are masked like headers (an upstream that echoes the request gets the ref back). Host rules ignore a trailing root dot (`host.`), and IPv4 CIDR rules also match NAT64, IPv4-compatible and 6to4 forms. When the policy cannot be loaded, the last cached one is kept for 2 s more, and with none cached the fetch is `unavailable` (fail closed).

### 5.6 Latency budget for one bridge call (target p50 200 µs / p99 1.5 ms)

| Segment | p50 budget |
|---|---|
| shim: serialize + JS RPC to host `Bridge` | 20 µs |
| host → UDS → Bandit (HTTP/1.1 parse) | 60 µs |
| inflight lookup + op bit + grants + limit counters | 5 µs |
| op work (ETS-backed, e.g. KV get on local owner) | 30 µs |
| response encode (Jason) + UDS back + JS parse | 60 µs |
| slack | 25 µs |

Remote shard owner adds about 300 µs (P14). Connectors and `net.fetch` are dominated by the remote side and excluded.

Open questions — none.

Risks
- Bandit per-connection process scheduling under 50k calls/s. S6 measures it; the fallback is the multiplexed WebSocket.

---

## 6. Hook catalog

### 6.1 Catalog as data

`Ket.Scripts.HookCatalog` (compile-time module) is the single source of truth. Each family entry has `id`, `index`, `request_path?`, `always_durable?`, `sync: {default_timeout_ms, max_timeout_ms, fail_mode, waits_before, result_schema, effects_allowed}`, `background: {effects_allowed}`, `ctx_schema`, `ops_allowed` (per variant), `max_handlers`, `tier` and the `call_site` subsystem. The `.background` entry of every family is derived, not hand-written. It is exported to `packages/script-types/hooks.json`. CI fails if that file is stale; docs and dts tests read it.

R-36 (17 §3) adds the fields `role` (trigger, manipulator, provider), `stage`, `compose` (replacing `fanout`, adding `deny_wins` and `merge`), `background_only`, `request_chain`, `writes`, `cacheable`, `groupable` and `example`, and plans 82 more families across every subsystem (17 §5); a planned family joins this catalog and the §6.2 table when its row is built.

Hook-id grammar: `<family>[.background][:<key>]`. Keyed families: `ai.provider.convertRequest:<slug>` (and `convertResponse`, `convertStream`, `convertError`), `events.trigger:<event>`, `flags.evaluate:<flag>`, `schedules.cron:<name>`, `jobs.run:<name>`, `computed.compute:<key>`, `http.route:<METHOD> <path>`, `webhooks.receive:<name>`, `cohorts.entered:<key>`, `cohorts.left:<key>`, `journeys.node:<slug>`, `messaging.provider.send:<slug>`, `messaging.provider.callback:<slug>`, `insights.transform:<name>`, `policies.target:<policy>`, `policies.decide:<policy>`. Hook ids are always the dotted script-API path (01 §15): e.g. `feedback.surveyResponse`, `ai.conversation.newMessage.background`. For keyed families the suffix goes before the key (`events.event("signup").trigger.background` → `events.trigger.background:signup`), so a key that contains dots stays unambiguous. Every hook uses assignment-style registration (`x.y = fn`, `x.y.background = fn`, or either with `hook(opts, fn)`); there are no `onX(fn)` registration functions. The 01 entry `flags.evaluate` is the family name.

### 6.2 Catalog

Every hook path has two variants (R-5), with one exception: the four `ai.provider.*` conversion hooks, `insights.transform:<name>`, `journeys.node:<slug>` and the two `messaging.provider.*` hooks (R-28) have only the sync variant (the call site cannot proceed without the result), and registering `.background` on one is a deploy-time error (`effect_rejected`-style `invalid_input:no_background_variant`). Their catalog entries set `no_background: true`. `journeys.node`, `messaging.provider.*` and `schedules.cron` take a definition argument in the script API (`journeys.node(slug, def)`, `messaging.provider(slug, def)`); manifest extraction stores it with the handler (05 §11.1.1, §11.4.1), and one slug has at most one handler per env (`max_handlers` 1; a second deployment registering it is `conflict`).
- **Sync** — the plain path (`crash.report = …`, id `crash.report`). **Awaited**: the call site waits for the handler, bounded by the sync timeout, and uses its result and effects before the step named in the column "Sync: call site waits before". The handler may pull data (KV, connectors, `fetch`) within that budget. On request-path hooks (§5.4) that wait is on the app's request. Post-ack hooks never hold the SDK or app request (ingest acks at WAL fsync, ADR-06); they hold only the named next step.
- **`.background`** — the path plus `.background` (`crash.report.background = …`; ids `crash.report.background`, `events.trigger.background:<name>`). **Never awaited.** At-most-once by default; `hook({durable: true}, fn)` makes it durable (at-least-once with retries, §10). Timeout 5 s / 30 s, durable 30 s / 15 min. The return value is ignored. Effects are applied to the stored object when they arrive. Effects that only mean something before the call site moves on are rejected with `effect_rejected`: `crash.skip_alerts`, `crash.set_fingerprint`, `ai.set_params`, `ai.set_messages`, `ai.add_fallback`, `ai.block`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`, `messaging.*`. `ai.conversation.*` effects from a background AI hook apply from the next request (04 §9.3). Background invocations are shed first under load (§6.3).
- Families marked **always durable** already run inside a job, so there is nothing to wait for: the plain path is durable and `.background` is accepted as an alias with the same behaviour.
- A script may register both variants of one path; they are separate hook ids with separate handlers.
- "—" in the waits column means nothing downstream depends on the hook; sync and `.background` then differ only in shedding order and in the per-invocation limits (§5.4).

```ts
capabilities({ kv: "write" });

crash.report.background = async (ctx) => {                        // id crash.report.background: never awaited
  await utils.slackWebhook(secrets.ref("opsSlack"), { text: `${ctx.issue.shortId}: ${ctx.issue.title}` });
};
events.event("signup").trigger.background = hook({ durable: true }, async (ctx) => {   // id events.trigger.background:signup
  await ctx.user?.kv.incr("signups_seen");
});
ai.conversation.newMessage.background = async (ctx) => {          // after the response, full usage; effects from the next request
  if (ctx.user && ctx.user.spending.day.costMicros > 2_000_000) ctx.conversation.setModel(ctx.models("cheaper"));
};
ai.onRequest.beforeSend = (ctx) => { if (ctx.request.metadata["debug"] === "1") ctx.logMode("full"); };   // sync: this request only
```

Timeouts are default / max and apply to the sync variant.

| Hook id (sync; `.background` is derived) | Script API | Fires when (call site) | Sync: call site waits before | Sync timeout | On error / timeout | Result → effects | Tier |
|---|---|---|---|---|---|---|---|
| `events.trigger:<name>` | `events.event(n).trigger` | after WAL ack, for each matching event, at the user's shard owner (ingest) | the user's next sync event or lifecycle hook (per-user order, §6.3) | 5 s / 30 s | logged; the user's lane moves on | effects: none. Writes via bridge | v1 |
| `events.transform` | `events.transform` | per batch ≤ 1000 events between WAL and batcher (ingest) | the batch goes to the batcher | 200 ms / 1 s | **fail-open**: batch passes unchanged, counter | returns `{drop?: ids[], set?: {id: props}}` | v1; call site, step order and test panel: 23 §4.3–§4.6 (R-42) |
| `users.created` / `users.identified` / `users.merged` | same | first User row / anonymous → identified / two users merged (users) | the user's next sync event or lifecycle hook (same lane) | 5 s / 30 s | logged | — | v1 |
| `users.deleted` | `users.deleted` | DSR delete executed (compliance) | the DSR is marked complete (**always durable**) | 60 s / 15 min | retried. Then a DSR "partial" flag and alert | — | v1 |
| `sessions.ended` | `sessions.ended` | session closes (30 min idle) (analytics) | — | 5 s / 30 s | logged | — | v1 |
| `cohorts.entered:<k>` / `cohorts.left:<k>` | `cohorts.cohort(k).entered/left` | dynamic cohort recompute diff (cohorts) | the recompute job finishes (**always durable**) | 30 s / 15 min | retried | — | v1 |
| `crash.report` | `crash.report` | after crash stored and grouped (crashes) | alert rules run for this occurrence | 5 s / 30 s | logged; defaults stand, alerts fire | effects `crash.set_priority`, `crash.add_tags`, `crash.assign`, `crash.ignore`, `crash.skip_alerts` | v1 |
| `crash.beforeGroup` | `crash.beforeGroup` | before fingerprinting, sampled (crashes) | fingerprinting | 20 ms / 100 ms | **fail-open**: default fingerprint | effect `crash.set_fingerprint` | v1 |
| `crash.issueCreated` / `crash.regressed` | same | new issue / resolved issue reappears (crashes) | issue alert rules | 5 s / 30 s | logged | same effects as report | v1 |
| `feedback.submitted` | `feedback.submitted` | feedback stored (feedback) | feedback notifications and triage | 5 s / 30 s | logged | `feedback.set_category`, `feedback.add_tags`, `feedback.set_sentiment` | v1 |
| `feedback.surveyResponse` | `feedback.surveyResponse` | survey answer stored (feedback) | survey-response notifications | 5 s / 30 s | logged | — | v1 |
| `ai.conversation.newMessage` | `ai.conversation.newMessage` | request with a conversation accepted, stage 3 of the routing pipeline (04 §7.1) | the conversation override is read and the request is routed | 50 ms / 500 ms; **400 ms / 1000 ms when the script declares `ai:["decide"]`** | **fail-open**: no new overrides | effects `ai.conversation.set_model`, `ai.conversation.set_model_reasoning_effort`, `ai.conversation.set_metadata`, `ai.conversation.clear_overrides` apply to **this** request and stick; `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior` | v1 |
| `ai.conversation.started` | `ai.conversation.started` | first request of a conversation, stage 3 (AI) | same as `newMessage` (runs first) | same as `newMessage` | same | same | v1 |
| `ai.conversation.ended` | `ai.conversation.ended` | conversation idle timeout (AI) | — | 5 s / 30 s | logged | `ai.conversation.*` (from the next request) | v1 |
| `ai.onRequest.initialPickModel` | `ai.onRequest.initialPickModel` | stage 4 of the routing pipeline (AI proxy) | routing | 50 ms / 500 ms; **400 ms / 1000 ms when the script declares `ai:["decide"]`** | **fail-open**: the stage-3 choice stands | returns `ModelRef \| alias \| (ModelRef\|alias)[] \| undefined`; effects `ai.set_params`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`, `ai.conversation.*` | v1 |
| `ai.onRequest.resolveAlias` | `ai.onRequest.resolveAlias` | stage 4b of the routing pipeline: a `$$ket:alias=<alias>` placeholder is resolved (AI proxy, R-27) | routing | 20 ms / 200 ms | **fail-open**: the alias table and env rules resolve it | returns a raw `ModelRef`, an alias placeholder (≤ 3 hops) or `undefined`; no effects | v1 |
| `ai.onRequest.beforeSend` | `ai.onRequest.beforeSend` | after target pick, before provider call (AI) | the provider call | 30 ms / 500 ms | **fail-open** by default. `hook({onError:"closed"})` → 503 `hook_failed` (for guardrails) | effects `ai.set_params`, `ai.set_messages`, `ai.add_fallback`, `ai.block`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior` | v1 |
| `ai.onRequest.onError` | `ai.onRequest.onError` | provider error before first byte (AI) | the retry | 50 ms / 500 ms | fail-open: router's default fallback chain | returns `ModelRef \| undefined` (retry with) | v1 |
| `ai.provider.convertRequest:<slug>` | `ai.provider(slug).convertRequest` | step 7 of the AI request lifecycle for a `custom` provider, per attempt (AI proxy, 04 §4.4) | the upstream call | 50 ms / 500 ms | **fail-closed**: attempt fails `502 provider_script_failed`, router tries the next target | returns `AiUpstreamRequest`; no effects. Single handler (the provider's attached script). No `.background` variant | v1 |
| `ai.provider.convertResponse:<slug>` | `ai.provider(slug).convertResponse` | non-streaming upstream response complete, `custom` provider (04 §4.4) | the client response and accounting | 50 ms / 500 ms | **fail-closed**: as above | returns `AiClientResponse` (body in the client format, plus usage units). No `.background` | v1 |
| `ai.provider.convertStream:<slug>` | `ai.provider(slug).convertStream` | a coalesced batch of upstream stream events, then once more with `final: true` (04 §4.4) | the next client chunk | 20 ms / 200 ms per batch | **fail-closed**: stream ends with a mid-stream error event (04 §3.5) | returns `AiStreamResult {emit, state, usage}`. No `.background` | v1 |
| `ai.provider.convertError:<slug>` | `ai.provider(slug).convertError` | upstream status ≥ 400 from a `custom` provider (04 §4.4) | the retry/fallback decision | 20 ms / 100 ms | **fail-open**: default classification by HTTP status (04 §7.7) | returns `AiErrorVerdict`. Optional. No `.background` | v1 |
| `ai.onResponse` | `ai.onResponse` | upstream finished, usage known (AI) | Ket sends the final bytes and emits the request row (04 §9.3) | 50 ms / 500 ms | **fail-open**: response completes unchanged | effects `ai.tag`, `ai.set_log_mode` (this row), `ai.conversation.*` (from the next request) | v1 |
| `ai.satisfactionEstimated` | `ai.satisfactionEstimated` | satisfaction estimate written (AI) | — | 5 s / 30 s | logged | — | v1 |
| `ai.budgetExceeded` | `ai.budgetExceeded` | budget threshold crossed (AI budgets); the budget's own action applies regardless | — | 5 s / 30 s | logged | — | v1 |
| `ai.eval.score` | `ai.eval.score` | an evaluator scored a sampled request (AI evals) | — | 5 s / 30 s | logged | `ai.conversation.*` | later |
| `dataset.preprocess` | `ai.dataset.preprocess` | an eval dataset preprocess (dry run or apply) sends a batch of 1–200 entries to the chosen script (04 §15.3; added Milestone F, owner item 3g) | the batch is written to the new dataset | 10 s / 60 s | **fail-closed**: the preprocess stops with the error | returns `DatasetEntry[] \| undefined` (undefined keeps the batch). No `.background` | v1 |
| `flags.evaluate:<key>` | `flags.flag(k).evaluate` | server-side eval of a flag whose env rules contain a `script` rule (flags) | the evaluation result | 20 ms / 50 ms | **fail-open**: rule result without the script rule | returns variant key `\| undefined`. Cached per (user, flag, cfg_v) 60 s in shard | v1 |
| `schedules.cron:<name>` | `schedules.cron(name, expr).run` | minute scheduler (Oban) | the job finishes (**always durable**) | 60 s / 15 min | retried; missed runs not backfilled (opt-in `catchUp: true`) | — | v1 |
| `jobs.run:<name>` | `jobs.job(name).run` | `jobs.enqueue` (Oban) | the job finishes (**always durable**) | 30 s / 15 min | retried → discarded (dead letter) | — | v1 |
| `computed.compute:<key>` | `computed.value(k).compute` | `/c/v1/compute/<key>` miss (computed) | the response | 200 ms / 2 s | serve stale if present, else 503 `compute_failed` (**fail-closed**) | returns value; cached `ttlMs` | v1 |
| `http.route:<M> <path>` | `http.route("GET /x/:id").handle` | `/c/v1/fn/<script>/<path>` (computed edge) | the response | 1 s / 10 s | 500 problem+json `script_error` (**fail-closed**) | returns `Response \| JsonValue` | v1 |
| `webhooks.receive:<name>` | `webhooks.incoming(n).receive` | `POST /i/v1/hooks/<whk_id>` after signature verified in Elixir; request persisted then 202 (pipelines) | the job finishes (**always durable**) | 30 s / 15 min | retried → dead letter | — | v1 |
| `messaging.beforeSend` | `messaging.beforeSend` | before each message delivery (messaging send pipeline, 05 §11.3) | the delivery | 50 ms / 200 ms | **fail-open**: send unchanged | effects `messaging.cancel`, `messaging.set_var` | v1 |
| `messaging.provider.send:<slug>` | `messaging.provider(slug, def).send` | step 11 of the send pipeline for a channel connection with `provider = 'script:<slug>'` (05 §11.4.1), inside the delivery job | the delivery status | 10 s / 30 s | **fail-closed**: counts as `retry` (Oban backoff, ≤ 5 attempts, then `failed:provider_error`); never reported sent | returns `ProviderSendResult` (`sent` / `rejected` / `retry`); no effects. Single handler per slug. No `.background` (R-28) | v1 |
| `messaging.provider.callback:<slug>` | `messaging.provider(slug, def).callback` | `POST /api/v1/messaging/callbacks/script/<chn_id>` for a script-provider connection (05 §11.4.1) | the HTTP answer to the provider | 2 s / 10 s | **fail-closed**: 500, so the provider retries | returns `ProviderCallbackResult` (delivery events, optional response); no effects. Optional. No `.background` (R-28) | v1 |
| `journeys.node:<slug>` | `journeys.node(slug, def).run` | a journey reaches a `custom` node using this slug (05 §11.1.1); replaces the per-journey step hook (R-28) | the enrollment advances on the returned port; `execution: "sync"` in the step job, `"durable"` (default) in its own job (**always durable** then) | sync 5 s / 30 s; durable 30 s / 15 min, `maxAttempts` 1..20 (default 3) with backoff | the node's `error` port if declared, else the journey's `on_error` (`fail` / `exit`) | returns `{port, data?}`, validated against the definition (`outputs`, `output` schema ≤ 4 KB); effect `journeys.set_var`. Single handler per slug. No `.background` | v1 |
| `insights.transform:<name>` | `insights.transform(name).run` | an SQL insight or view tile using that transform renders, or `insights.transforms.test` (02 §10.9); runs on the **sandbox pool** | the tile result | 2 s / 10 s | tile shows the untransformed table plus the error | returns `InsightTransformResult` (a table, or tables + blocks); no effects, no bridge ops, no `net.fetch`; transform scripts declare no capabilities. No `.background` | v1 |
| `policies.target:<policy>` | `policies.policy(k).target` | each fit of the policy, for its targets of kind `script` (05 §8.6) | the fit uses the target (**always durable**) | 30 s / 15 min | retried; then the last target is kept | returns `{dims}` or `{cohort}` | v1 |
| `policies.decide:<policy>` | `policies.policy(k).decide` | each assignment batch of ≤ 1000 users (05 §8.6) | the batch is written (**always durable**) | 30 s / 15 min | retried; then the model's choice stands | returns overrides `{userId: assignment \| null}`, validated against the candidates and caps | v1 |
| `krm.statusChanged` | `krm.statusChanged` | a KRM monitor went online, degraded, offline or disabled, after the change commits (26 §15.3) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `krm.checkChanged` | `krm.checkChanged` | a health check of a monitor's status report turned up or down (26 §15.3) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `krm.configApplied` | `krm.configApplied` | a KRM agent acked or rejected a config version (26 §15.3) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `railway.deployChanged` | `railway.deployChanged` | the latest deployment of a tracked Railway service changed id or status, with the previous status, commit and author: Railway's notification webhook or the poller, one firing per deployment and status (27 §18.2, §16 idea 1) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `railway.replicasChanged` | `railway.replicasChanged` | a replica of a tracked Railway service appeared, changed status, retired, or joined or left the cluster (27 §18.2) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `railway.scaleApplied` | `railway.scaleApplied` | a Railway scale change finished (`done`, `failed`, `rolled_back`), manual or autoscale (27 §18.2) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `cloudflare.workerException` | `cloudflare.workerException` | an uncaught exception of a Cloudflare worker, from a Worker trace or log, a Workers Trace Events row or the Tail Worker, once per exception whichever path came first (28 §18.2, §19 idea 2) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `cloudflare.deployChanged` | `cloudflare.deployChanged` | a tracked Cloudflare worker got a new active deployment, with its versions and the version before (28 §18.2, §19 idea 3) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |
| `cloudflare.deliveryChanged` | `cloudflare.deliveryChanged` | a Cloudflare destination or Logpush job went silent, recovered, lost its worker export or has an error at Cloudflare (28 §9, §18.2) | — (trigger; `.background` too) | 5 s / 30 s | logged | — | v1 |

Added (R-37, 18 §11–§12): a job may run on cron schedules declared in code with `jobs.job(name).cron(expr, opts)` or added per env in the dashboard; a fire enqueues `jobs.run:<name>` with the schedule's args (`script_schedules` rows of kind `job`, one run per occurrence across nodes).

**External handlers (R-30, 12 §5).** A script with `runtime = 'external'` handles hooks with an n8n, Node-RED, Activepieces or Windmill workflow (or any HTTPS URL) instead of code: Ket POSTs a Standard-Webhooks-signed JSON payload with the ctx snapshot (PII masked by default) and records the call as an invocation. Only hooks no call site waits on are eligible: every `.background` variant, the always-durable families without a result (`schedules.cron:<name>`, `jobs.run:<name>`, `webhooks.receive:<name>`, `users.deleted`, `cohorts.entered:<k>`, `cohorts.left:<k>`), and `journeys.node:<slug>` of a durable node in reply mode (the JSON reply is its `{port, data}` result). Sync request-path and result hooks (`ai.onRequest.*`, `ai.provider.*`, `events.transform`, `crash.beforeGroup`, `flags.evaluate:<key>`, `computed.compute:<key>`, `http.route:<M> <path>`, `insights.transform:<name>`, `policies.*`, …) are refused at deploy (`invalid_input:hook_not_external`). The rule is computed from `hooks.json`; no hook family is added.

**Planned families (R-34, R-35; 16 §6.2).** The AI search hooks (engine registration, beforeQuery, pickEngine, afterResults, format) and the tool-call hooks (trigger, background-only; processor; handler) are specified in 16 §5.6 and §6 and join this table and `hooks.json` with roadmap #303, #307, #308 and #309; until then 16 writes their ids in bold, not code. Pick hooks (`ai.onRequest.initialPickModel`, `ai.onRequest.onError`, the R-27 resolveAlias hook and the search engine pick) return fallback chains and `disableFallbacks` as 16 §14 defines; their contexts carry benchmark and provider data (16 §13.6).

Rules common to every hook:
1. **Fan-out**: several scripts may register the same hook id in an env, at most `max_handlers` (request-path sync 3, everything else 20). Order is `priority` ascending, then script slug.
   - Sync "pick" hooks (`initialPickModel`, `onError`, `flags.evaluate`, `computed.compute`): the first defined result wins and later handlers are skipped. All handlers share one deadline.
   - Sync "effect" hooks (`beforeSend`, `beforeGroup`, `transform`, `newMessage`): handlers run sequentially, each seeing the previous handler's applied view. Effects are concatenated, and the later write wins on conflict.
   - Other sync hooks: handlers run concurrently and the call site waits for all of them (one shared deadline).
   - `.background` and durable hooks: independent invocations run concurrently.
   - R-36 (17 §4): composition follows the family's role (`deny_wins` validators, `merge` providers), an env may pin the handler order of a hook id (Op `script_handlers.set_order`), and one budget bounds all sync script work of a request.
2. **Prefilter**: `hook({when: "<expr>"})` is a KEX expression (OD-45) compiled with the flags expression engine and evaluated in Elixir on the ctx snapshot. If false, there is no invocation and nothing is recorded except a counter.
3. **Sampling**: `hook({sample: 0.1})` is a deterministic hash on the trigger id.
4. **Loops**: `events.trigger` from a script carries `depth+1`. At depth > 3 → `forbidden_capability:depth`. A script's event never re-enters the same `(script, hook)` in its own chain.
5. **Circuit breaker** per `(dpl, hook)`: 5 consecutive failures, or > 50 % failures over ≥ 20 calls in 10 s → open 30 s (`status: circuit_open`, fail mode applies) → half-open with 1 probe.
6. **Deadline propagation**: the caller passes the remaining budget. Elixir never invokes when `remaining < 2 ms + p50(hook)`; that counts as `rejected`. p50 is a streaming median per `(deployment, hook)` per scripts node; each such rejection moves it one step down, so a hook that was slow once is retried eventually.
7. **Results are validated** against `result_schema`. Invalid → treated as an error (status `invalid_result`, counted by the breaker). The checks cover the shapes call sites read: `ModelPick` (alias or id string, list, `{model}`, `{chain}`), a flag variant (string or `{variant}`), `TransformResult` (`drop` ids, `set` objects), `PolicyTargetResult` (`{dims}` or `{cohort}`), the AI provider and insight results (objects); `null` is always "no result".

### 6.3 Dispatch path (`Ket.Scripts.Dispatch`)

```
call site ──► Dispatch.run(env_id, hook_id, ctx_fun, opts)        # ctx_fun is lazy: no ctx built if no handlers
  1. registry = :ets.lookup(:ket_cfg, {:scripts, env_id})          # compiled: hook_id → [handler]; sync and .background ids side by side
     (events: MapSet of subscribed names; ingest checks membership per event, ≈ 0.1 µs)
  1b branch routing (§21.7), only when the snapshot has branch flags whose scope matches this hook id:
       evaluate each in-scope branch flag once (Ket.Flags.Eval.evaluate/3, memoized per invocation)
       handlers = by_selection[{hook_id, variant tuple}]       # per-env LRU (1024 entries), compiled on miss from the route lists
     no branch flag in scope → handlers come straight from step 1 (zero overhead)
  2. for each env-set handler: canary pick (bucket(user||trigger_id) < canary_bp ? canary : stable); branch handlers have no canary
  3. prefilter / sample / breaker
  4. variant dispatch:
       sync, request path → Runtime.invoke(proc, req, deadline) in the caller's process (no extra hop);
                            a step of the request's group when it has one (R-36, 17 §7)
       sync, post-ack     → Task under the call site's supervisor; the call site awaits it before its next step
                            (event and user-lifecycle hooks: through the user's lane, below)
       .background        → Task.Supervisor (bounded: 2 × procs × max_inflight); queue full → status shed. Shed first under load
       durable            → see §10
  5. Effects.apply(hook, effects, ctx)    # pure → returned to the call site for sync; applied via the owning context for .background
  6. Observe.record(invocation)           # → CH batcher, never blocks
```

Load shedding order when the `:default` pool is saturated: `.background` first, then post-ack sync (recorded `shed`; the call site continues as if the hook failed), and request-path sync last (`rejected`, fail mode applies).

**[added] Cluster.** Every node holds every env's compiled registry (`Ket.Scripts.Dispatch.Registry`, started per node): `install` applies it locally and broadcasts it on PubSub `scripts:registry`; a node keeps the newer version, and a starting node asks its peers for theirs. `reload(env)` re-reads it from the deployments store (Op `script_handlers.reload`). A node without the `scripts` role forwards each invocation to a member of the `Ket.Cluster` group `:scripts` (picked by trigger id) with `:erpc`: request-path sync waits for the remote outcome, post-ack sync is a local task around the call, `.background` a cast, always-durable jobs call `run_job` remotely; with no scripts node the handlers count as `rejected`. Per-hook counters (invocations per status) and the p50s are kept per scripts node and merged by the Ops `script_handlers.stats`, `script_breakers.list` and `script_breakers.reset`. Loop protection (rule 4) is the dispatcher's `origin` option: handlers whose `script|hook` is in the event's chain are skipped, and the invocation's depth reaches the bridge.

**[added] `http.route` and `computed.compute` at the edge.** Routes take GET, POST, PUT, PATCH, DELETE; HEAD runs the GET route without a body; a path only other methods match is `405` with `Allow` (only methods the caller may use, so sk-only routes stay hidden from a pk); preflights are answered by the edge, since they carry no key (as built, Milestone B: a `/c/v1/fn` preflight reflects the request `Origin` with `access-control-allow-credentials: true`, and every edge preflight echoes `access-control-request-headers`; the actual response still decides what a page may read). Route options come from `hook({auth, cors, rateLimit}, fn)`: `cors` replaces the edge's `*` on the actual response with the listed `Origin` (plus `vary: origin`, credentials, expose headers), `rateLimit` adds a token bucket per route and caller (`ip`, `key` or `user`; 429 + Retry-After). Request ctx: `url`, a non-UTF-8 body as `body_base64`; a result may answer `body_base64` (the shim does this for a non-text `Response`). Streaming responses are not part of the invoke protocol. Both build `ctx.user` as the full `HookUser` snapshot of the verified user (props and counts from the shard profile within 5 ms, `propsLoaded`, the per-user flag overrides). `computed.compute`: each `(env, key, user, params)` has one owner among the edge nodes (rendezvous hash), which runs the single flight for the cluster; a result with no params for the key's own scope is written through `Ket.Computed.put` (so `/c/v1/values`, the streams and `computed.updated` webhooks see it); "no result" is remembered 5 s; `POST /c/v1/compute:batch` takes up to 20 `{key, params}`; a stream subscribing to a missing or expired value with compute handlers starts that compute, and its write-through is pushed.

**Event and user-lifecycle hooks go through the user's shard owner** (`events.trigger:<name>`, `users.*`, both variants). This makes example 2 correct under at-least-once delivery and gives sync event hooks a per-user order:

```
edge (post-WAL-ack) ──► Ket.Shard.dispatch_events(env_id, user_id, [{uuid, name, ts}], wal_pos)   # one cast per user per batch
  at the owner partition (serialized per user):
    a. seen?(uuid) in the per-user recent-uuid set (bounded LRU: 4,096 uuids or 24 h per user, ETS) → skip hooks AND counter
    b. counter[{user, name}] += 1                      # the same counter that serves ctx.userTriggerCount
    c. ctx = build_ctx(event, user_snapshot, userTriggerCount: counter value after b)
    d. sync handlers  → append {hook, ctx} to the user's lane (a queue in the partition state, ≤ 64 per user; overflow → shed)
                        the lane head runs as a Task (invoking on a scripts node via Ket.Cluster.call when needed);
                        its completion message starts the next entry. The partition process itself never waits on an invocation
       .background    → Dispatch.run(...) immediately, unordered
  anonymous events (no user): no counter, no lane, dedupe by uuid in a per-env LRU (1M entries) on the receiving edge node
```

- The lane is what "sync" means for an event: a user's hooked events run one at a time in trigger order, so a handler sees the KV writes of that user's previous event. The lane is in memory; if the owner moves or crashes, queued entries are lost (sync event hooks are at-most-once, like `.background` without `durable`).
- `Ket.Shard.record_activity/2` (02 §6.9) keeps updating last-seen for *all* events. For hooked names, the counter increment moves into `dispatch_events` so count and invocation are one serialized step.
- KV writes from hooks carry `idem = <inv.idempotencyKey>:<hook>:<seq>` and `idempotencyKey` is derived from `(dpl, hook, event uuid)`, so a replayed or re-delivered invocation's `kv.set`/`kv.incr` are no-ops even after the uuid LRU has rolled over or the owner moved.
- Guarantee (documented in `docs/guides/scripts/delivery-semantics.md`): **sync and `.background` hooks are at-most-once per event uuid, durable hooks at-least-once; Ket User Store, flag-override and offer writes are effectively once per event uuid** either way. `net.fetch`, connectors and `events.trigger` side effects of durable hooks are at-least-once (non-GET `net.fetch` from durable invocations sends `Idempotency-Key`).
- Chaos test `dup_batch_two_nodes_plus_replay` (§17).
- **As built (Milestone B, #50).** `Ket.Scripts.EventHooks` (called by `Ket.Ingest.FanOut`, configured since scripts depends on ingest) → `Ket.Shard.dispatch_events(env, user, [{uuid, name, lane_job, spawn_job}], opts)`, one call per user per batch, safe to retry. The recent-uuid set is kept in memory at the owner (4,096 uuids or 24 h, volatile field `:w`) and its last 10 minutes (at most 256 uuids, field `:u`, pruned by age on every write, so the row rewritten per hooked event stays a few KB) are **persisted** with the counters in the user's `shard_state` row, and the owner partition starts an op's jobs only once that state is committed (fail-open after 250 ms of a slow store; a job-carrying op brings the partition's flush forward to within 10 ms, not at once, so commits still coalesce), so dedupe holds across handoffs and owner restarts, not only in memory; a replay after an owner crash re-runs only events whose dedupe record was never committed (those had not run). Counters are `"e:" <> name` in `:c`, so `merge_user` adds them up; a counter the target has not created yet waits in `:s` and is added to the target's own seed when it is created (seeds are by derived user id, #27). Lanes are per-user queues in the partition (≤ 64 queued, overflow `shed`); a handoff drops queued lane entries (`moved`) while `.background` jobs accepted before it still start; a draining owner starts the spawn jobs it accepted. An event with both variants is dispatched once, from the sync step. The edge waits for the sync outcomes in a collector process until the largest handler timeout, capped by `KET_INGEST_SYNC_HOOK_MAX_MS` (one deadline for the whole batch: every owner call and seed count gets what is left, owner calls not started by then count `timed_out`, and an owner call that may have applied keeps waiting for its outcomes), and reports per event (`ok`, `timed_out`, `failed`; duplicates count nowhere); a lane entry still running keeps running. Counter bootstrap: a counter the owner lacks is seeded once from `user_event_counts` (`Ket.Scripts.EventHooks.StoredCounts`, 200 ms, else 0). Anonymous events (no app user) get `ctx.user` with the anonymous id, `userTriggerCount: 0`, and dedupe per edge node in two generations of 500k uuids (the 1M bound is per node, not per env). The bridge acts for the app user only on verified events. Not built here: `users.*` lifecycle hooks through the lane (their call sites do not exist yet) and the WAL position argument (#51's consumer brings replays through this same call).

Open questions — none. Resolved: `ai.conversation.newMessage` is sync, effects apply to the current request; `.background` is the async variant (OD-05, R-5). Priority scale: 5 = most urgent (OD-06).

Risks
- Sync hooks add their full latency to AI TTFT and flag eval. A conversation request that runs `newMessage` and `initialPickModel` pays two invokes (04 §7.4). `smartDecide` costs a model round trip (100s of ms). Manifest extraction raises the default deadline of sync AI request hooks in scripts that declare `ai:["decide"]` to 400 ms (max 1000 ms) and the deploy diff shows the TTFT cost; `smartDecide` resolves `undefined` on timeout. The dashboard shows a per-hook p99.
- A slow sync event hook delays that user's later sync event hooks (the lane), not other users. Authors who do not need order use `.background`; the deploy diff warns when a sync `events.trigger` handler's p99 exceeds 1 s.

---

### 6.4 Hook output cache (`deps`, R-27)

A sync hook whose catalog entry has a result (`result_schema` set; every sync family except `http.route` and the `ai.provider.*` conversion hooks, which HookCatalog marks `cacheable: false`) may declare `deps` in its options. The result is then cached and the script is not invoked while the inputs it depends on are unchanged.

```ts
// a router that only looks at the user's plan: re-runs only when that property changes (or on redeploy)
ai.onRequest.initialPickModel = hook({ deps: ["user.props.plan"] }, async (ctx) =>
  ctx.user?.props.plan === "pro" ? ctx.models("smart") : ctx.models("fast"));
```

- **Paths** (`HookDep`): `user` (id, appId, props, counts, kv prefetch, evaluated flags, cohorts), `user.props[.k]`, `user.flags[.key]` (the evaluated variant per key for this user), `user.kv[.k]` (prefetched keys), `user.cohorts`, `user.counts`, `conversation[.field]`, `request.<field>` and `input.<field>` (the hook's own ctx input, e.g. `request.model`, `input.flagKey`), `config[.k]`, `env`. Manifest extraction rejects a path the family's ctx does not have (`conversation` only on hooks with `ctx.conversation`), more than 16 paths, and `deps` on a non-cacheable family.
- **Key**: `sha1(scv sha1 of the built bundle, hook id, registration index, env id, fingerprint)`, where the fingerprint is the SHA-256 of the canonical JSON of the declared paths' values as the ctx would carry them for this invocation. A redeploy changes the script sha1 and so misses; nothing has to be invalidated by hand. `user.flags` dependencies re-evaluate the flags in memory for the fingerprint (no bridge call).
- **Value**: the validated result and its returned effects (e.g. `ai.set_params`, `ai.tag`), re-applied on every hit in the same order. Errors, timeouts and `forbidden` results are never cached; `undefined` is.
- **Store**: node-local Cachex per env, LRU bounded by `KET_HOOK_CACHE_MAX_MB` (default 64), TTL `cacheTtlMs` (default 24 h, max 7 d). No cross-node sharing (the key is deterministic, so each node warms on its own). `scripts.cache.clear` (Op, `scripts:deploy`) drops an env's or one script's entries.
- **Read-only bridge**: a hook with `deps` gets only read ops: KV/users/computed/flags/experiments/policies reads, AppDB reads, `ai.complete`, `utils.smartDecide`, `net.fetch` with GET/HEAD. Every write, `events.trigger`, `jobs.enqueue`, `offers.*` and `journeys.enroll` fail with `KetError("read_only_cached_hook")`; the deploy diff shows the cached hooks and their deps.
- **Bypass**: `scripts.test`, replays, dry runs and scratch runs always invoke. The invocation log records `cache: "hit" | "miss" | "bypass"` (hits are sampled like other sync invocations), and the hook metrics show the hit rate per hook in the script page.
- **Correctness is the author's promise**: anything the handler reads that is not a declared path (time, `net.fetch` bodies, `ctx.config` without `config`, `ctx.models` metadata such as pricing or tags: a cached placeholder stays bound to its alias, but the choice made from old metadata stays too) can be stale until the TTL; the docs say so next to the option. As built (track I, #210 review): an `ai.onRequest.resolveAlias` key always includes `input.alias`, declared or not.
- **As built (track I, #209)**: the Op is `script_cache.clear` (registry names are `<resource>.<verb>`, one dot; `POST /api/v1/environments/{env_id}/scripts/cache/clear`, optional `script_id`, returns `cleared` summed over the scripts nodes). `Ket.Scripts.Dispatch.Cache` keys on the handler's version key (`scv_<id>:<bundle sha12>:<env>`), hook id, registration index (position in the manifest), env id and the fingerprint; `user.flags[.key]` is evaluated with `Ket.Flags.Snapshot` (trusted, without `flags.evaluate:<key>` hooks); a path that cannot be read (flags or config unavailable, a non-JSON value) bypasses. One Cachex per node holds every env's entries tagged with env and script; every 3 s the least recently used go while the total is over `KET_HOOK_CACHE_MAX_MB`, and entries over 256 KB (or a sixteenth of the bound) are not stored. An invocation in which any bridge call was refused (`forbidden_capability`, `read_only_cached_hook`) is not cached. `Dispatch.run/4` also takes `cache: false` (bypass). A canary target shares its stable handler's `deps` (its own version key keys it). Hits count as `ok` invocations but stay out of the p50 (rule 6). The per-hook counts are in `script_handlers.stats` (`cache: {hit, miss, bypass}`), the handler summaries of `script_handlers.list` carry `deps` and `cache_ttl_ms`, `script_versions.diff` lists the cached hooks of `to` (`hooks.cached`), and the script page shows them in the invocations page's Cache tab (deps, TTL, hits, misses, hit rate, Clear cache). Locally (`ket dev`, `@ket/script-test`) a deps handler always runs but gets the same read-only bridge.

## 7. Script API — `@ket/script-types` (authoritative `.d.ts`)

API version `2026-11`. The file is `packages/script-types/index.d.ts`; generated per-project types go in `.ket/env.d.ts` (§15.2). Normalizations of the owner's examples (01 §15): only `utils`; `length`; `ctx.models(alias)` with `.forDeciding()`; `ctx.user` (nullable); `setPriority(1..5)`, 5 = most urgent (OD-06); epoch-ms times; `utils.today()` is a function in the project timezone (OD-07); Discord fields use Discord's names (`content`, `files`). Owner rulings built in: every hook property has a `.background` variant (R-5); `ctx.spending` is the environment and per-user data, including spending, is under `ctx.user` (OD-04); `ctx.logMode()` per AI request (OD-55).

```ts
// @ket/script-types — Ket script API, apiVersion "2026-11".
// Ambient globals in every Ket script. Members camelCase; data keys verbatim; times epoch-ms.
export {};

declare global {
  namespace Ket {
    // ───────── JSON & helpers ─────────
    type JsonPrimitive = string | number | boolean | null;
    type JsonValue = JsonPrimitive | JsonValue[] | { [k: string]: JsonValue };
    type JsonObject = { [k: string]: JsonValue };
    type Awaitable<T> = T | Promise<T>;
    type EpochMs = number;
    /** Autocomplete known names but accept any string. */
    type Open<T extends string> = T | (string & {});

    // ───────── Generated registry (augmented by `ket types` in .ket/env.d.ts) ─────────
    interface Register {}
    type RegOf<K extends string, D> = Register extends { [P in K]: infer T } ? T : D;
    type EventMap = RegOf<"events", Record<string, JsonObject>>;
    type EventName = Open<Extract<keyof EventMap, string>>;
    type EventProps<N extends string> = N extends keyof EventMap ? EventMap[N] : JsonObject;
    /** Untyped projects get `any` so plain-JS scripts (the owner's examples) type-check; `ket types` narrows it. */
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    type ConfigShape = RegOf<"config", Record<string, any>>;
    type SecretName = Open<RegOf<"secrets", string>>;
    type ModelAlias = Open<RegOf<"models", string>>;
    type ClientSlug = Open<RegOf<"clients", string>>;
    /** Project registries (01 §4.8): built-ins plus project-defined keys; never a closed union. */
    type PlatformKey = Open<RegOf<"platforms", "web" | "ios" | "android" | "server" | "desktop" | "other">>;
    type DeviceType = Open<RegOf<"deviceTypes", "desktop" | "mobile" | "tablet" | "bot" | "server" | "other">>;
    type FeedbackSource = Open<RegOf<"feedbackSources", "widget" | "api" | "crash_dialog" | "survey" | "estimated" | "email">>;
    /** Time windows (01 §4.9): calendar-aligned in the project timezone, week starts Monday. */
    type WindowUnit = "minute" | "hour" | "day" | "week" | "month" | "year";
    type ConnectorKind = "postgres" | "mysql" | "redis" | "mongodb" | "sqlite" | "clickhouse" | "http" | "prometheus" | "loki" | "tempo";
    /** "untyped" (no generated types) resolves to the intersection client, checked at runtime. */
    type ConnectorMap = RegOf<"connectors", Record<string, "untyped">>;
    type UserKvShape = RegOf<"userKv", Record<string, JsonValue>>;
    type UserProps = RegOf<"userProps", Record<string, JsonValue>>;
    type FlagMap = RegOf<"flags", Record<string, FlagValue>>;
    /** Boolean, multivariate (string), number and JSON (remote config) flags. */
    type FlagValue = JsonValue;
    type ComputedMap = RegOf<"computed", Record<string, JsonValue>>;
    type CohortKey = Open<RegOf<"cohorts", string>>;

    // ───────── Registration ─────────
    // Every hook property below is an accessor pair: `get x(): HookPoint<C>; set x(h: HookSlot<C, R>)`. Assigning registers the
    // sync variant; `x.background = …` registers the async one (R-5). Requires TypeScript ≥ 5.1 (unrelated get/set types).
    type Handler<C, R = void> = (ctx: C) => Awaitable<R>;
    interface HookDef<C, R> { readonly __ketHook: true; readonly handler: Handler<C, R>; readonly options: HookOptions<C>; }
    /** What a hook property accepts: a function, a hook(...) definition, or undefined to unregister. */
    type HookSlot<C, R = void> = Handler<C, R> | HookDef<C, R> | undefined;
    /** Reading a hook property returns its HookPoint. Assigning to the property registers the sync (awaited) variant;
     *  assigning to `.background` registers the async variant, which is never awaited and whose return value is ignored (R-5, §6.2). */
    interface HookPoint<C> { background: HookSlot<C> }
    /** A ctx path a cached hook result depends on (§6.4). Validated per hook family at manifest extraction. */
    type HookDep =
      | "user" | "user.props" | `user.props.${string}` | "user.flags" | `user.flags.${string}`
      | "user.kv" | `user.kv.${string}` | "user.cohorts" | "user.counts"
      | "conversation" | `conversation.${string}` | `request.${string}` | `input.${string}`
      | "config" | `config.${string}` | "env";
    interface HookOptions<C = unknown> {
      timeoutMs?: number;
      /** `.background` registrations only: run durably (retried, at-least-once, §10). Always-durable families ignore it. */
      durable?: boolean;
      /** durable only, 1..20, default 5 */
      maxAttempts?: number;
      /** lower runs first; default 100 */
      priority?: number;
      /** Prefilter evaluated server-side before invoking (KEX, 05 §3), e.g. "event.props.plan == 'free'" or "user.verified". */
      when?: string;
      /** 0..1 deterministic sampling on the trigger id */
      sample?: number;
      /** Sync hooks with a result only: cache the result (return value + returned effects) until one of these ctx paths
       *  changes, the script is redeployed or cacheTtlMs ends (§6.4, R-27). Declaring deps makes the bridge read-only.
       *  Anything else the handler reads (time, net.fetch bodies, ctx.config without "config") can be stale until the TTL. */
      deps?: ReadonlyArray<HookDep>;
      /** with deps: max age of a cached result in ms, 1000..604800000 (7 d), default 86400000 (24 h) */
      cacheTtlMs?: number;
      /** Loaded into ctx before invoking, so no bridge round trip is needed.
       *  props: wait up to 5 ms for the cached profile (default true for ai.onRequest.* and flags.evaluate:*, false elsewhere);
       *  if it is not ready, ctx.user.propsLoaded = false and ctx.user.props = {}. eventCounts fill ctx.user.counts. */
      prefetch?: { kv?: ReadonlyArray<Extract<keyof UserKvShape, string>>; eventCounts?: ReadonlyArray<string>; props?: boolean };
      /** Sync hooks that allow it (ai.onRequest.beforeSend): "closed" turns errors/timeouts into a blocked request. */
      onError?: "open" | "closed";
      /** cron only: run missed schedules after downtime */
      catchUp?: boolean;
      /** ai.* hooks only: include full request messages in ctx.request.messages (else []; lastUserMessage is always present). Keeps invoke bodies <= 16 KB. */
      needs?: ReadonlyArray<"messages">;
      /** http.route only: who may call it (default "sk"; "pk_verified" needs a ket-user-token for a pk). */
      auth?: "sk" | "pk" | "pk_verified";
      /** http.route only: CORS of the actual response (Origin echoed when listed; preflights are answered by the edge). */
      cors?: { origins: ReadonlyArray<string>; credentials?: boolean; expose?: ReadonlyArray<string> };
      /** http.route only: a token bucket per caller on top of the key's limit; 429 with Retry-After when empty. */
      rateLimit?: { perSecond: number; burst?: number; by?: "ip" | "key" | "user" };
    }
    interface Capabilities {
      kv?: "read" | "write";
      users?: "read" | "write";
      events?: ReadonlyArray<EventName> | "*";               // names this script may trigger
      connectors?: { [name: string]: "read" | "write" };
      computed?: "read" | "write";
      jobs?: boolean;
      ai?: ReadonlyArray<"decide" | "complete" | "prompts">;
      flags?: "read" | "override" | "write";
      offers?: boolean;                                       // ctx.user.offers.grant / revoke
      journeys?: boolean;                                     // journeys.enroll (permission messaging:send, R-28)
      messaging?: boolean;                                    // messaging.send: transactional sends (permission messaging:send, R-28)
      pii?: boolean;                                          // receive raw PII-tagged props (else masked)
      experiments?: "read" | "write";                     // read: get/list/results/compute/power; write: analyze/start/stop/conclude
      policies?: "read" | "write";                        // policies.policy(k): read = assignment/explain, write = update (05 §8.6)
      insights?: "read";                                  // insights.run / insights.export of saved insights and dashboards (R-33, 15 §10)
      notify?: ReadonlyArray<string> | "*";               // integrations utils.notify may send through (12 §2.5)
      adSpend?: "read" | "write";                         // utils.adSpend: read = query, write = upsert and the source's state (22 §9.4)
      annotations?: "read" | "write";                     // utils.annotations: read = list, write = create/update/delete (22 §20)
      legal?: "read" | "write";                           // utils.legal: read = documents, status; write = issue, send (22 §18)
      metrics?: "read";                                   // utils.metrics: KRM series, PromQL and monitors (26 §15.2)
      railway?: "read" | "admin";                         // utils.railway: read = status, replicas, edge logs, scale preview; admin = scale.apply (27 §18.1; `all` gives read)
      ketPeers?: { [name: string]: "read" | "write" };    // utils.ket.connect(name): write also runs Ops that are not reads (21 §10)
      obs?: "read";                                       // utils.obs: obs.query, PromQL, LogQL, TraceQL (21 §10); includes metrics: "read"
      cloudflare?: "read" | "admin";                      // utils.cloudflare: read = destinations, workers, edge log, Logpush jobs; admin = setWorkerExport (28 §18.1; `all` gives read)
      // No net or secrets entries: any host and any project secret are allowed (R-1, §5.5, §11).
    }

    // ───────── Common context ─────────
    interface Invocation {
      readonly id: string;                 // inv_…
      readonly hook: string;               // e.g. "events.trigger:signup"
      readonly attempt: number;            // 1-based; >1 only for durable retries
      readonly idempotencyKey: string;     // stable across retries
      readonly deadlineAt: EpochMs;
      readonly scriptVersion: string;      // scv_…
      readonly deployment: string | null;  // dpl_… (null in tests)
      readonly depth: number;              // events.trigger chain depth
      readonly dryRun: boolean;            // replay/test: writes are captured, not applied
    }
    interface Logger {
      debug(msg: string, attrs?: JsonObject): void; info(msg: string, attrs?: JsonObject): void;
      warn(msg: string, attrs?: JsonObject): void;  error(msg: string, attrs?: JsonObject): void;
    }
    interface BaseContext {
      readonly invocation: Invocation;
      readonly env: { readonly id: string; readonly slug: string; readonly kind: "production" | "staging" | "development" | "custom" };
      readonly project: { readonly id: string; readonly slug: string; readonly timezone: string };
      /** Dashboard config vars for this env (typed by `ket types`). */
      readonly config: Readonly<ConfigShape>;
      readonly models: ModelRegistry;
      readonly clients: ClientRegistry;
      /** The end user this invocation is about, or null. id/appId/verified are always present synchronously when a user is known. */
      readonly user: HookUser | null;
      /** Data passed by events.trigger(name, ctxOrOptions) from the invoking script, else {}. */
      readonly data: Readonly<JsonObject>;
      readonly log: Logger;
      /** Keep work running after the handler returns (bounded by the async budget). */
      waitUntil(p: Promise<unknown>): void;
      /** Serializable snapshot (what events.trigger(name, ctx) forwards as data). Excludes config and secrets. */
      toJSON(): JsonObject;
      /** Direct chat inference through the Ket AI proxy (R-29, 04 §16.1): a full OpenAI Chat Completions body in, the full
       *  chat.completion object out. Routing, budgets, guardrails and logging (origin "script") apply; no streaming
       *  (`stream: true` is invalid_input). Needs `ai: ["complete"]`. Unsupported params are dropped and listed in `ket.droppedParams`. */
      textModelInference(model: ModelRef | ModelAlias | string, request: ChatCompletionRequest, opts?: { timeoutMs?: number }): Promise<ChatCompletion>;
      /** Embeddings through the Ket AI proxy (R-29): OpenAI embeddings body in, the OpenAI list object out (float vectors). Needs `ai: ["complete"]`. */
      embeddingModelInference(model: ModelRef | ModelAlias | string, request: EmbeddingRequest, opts?: { timeoutMs?: number }): Promise<EmbeddingResult>;
    }

    // ───────── Direct model inference (R-29): OpenAI wire shapes, snake_case as on the wire ─────────
    type ChatContentPart =
      | { readonly type: "text"; readonly text: string }
      | { readonly type: "image_url"; readonly image_url: { readonly url: string; readonly detail?: "auto" | "low" | "high" } }
      | { readonly type: "input_audio"; readonly input_audio: { readonly data: string; readonly format: "wav" | "mp3" } }
      | { readonly type: "file"; readonly file: { readonly file_data?: string; readonly filename?: string } };
    interface ChatToolCall { readonly id: string; readonly type: "function"; readonly function: { readonly name: string; readonly arguments: string } }
    type ChatMessage =
      | { readonly role: "system" | "developer"; readonly content: string | ReadonlyArray<{ readonly type: "text"; readonly text: string }>; readonly name?: string }
      | { readonly role: "user"; readonly content: string | ReadonlyArray<ChatContentPart>; readonly name?: string }
      | { readonly role: "assistant"; readonly content: string | null; readonly tool_calls?: ReadonlyArray<ChatToolCall>; readonly name?: string }
      | { readonly role: "tool"; readonly content: string; readonly tool_call_id: string };
    interface ChatCompletionRequest {
      readonly messages: ReadonlyArray<ChatMessage>;
      readonly tools?: ReadonlyArray<{ readonly type: "function"; readonly function: { readonly name: string; readonly description?: string; readonly parameters?: JsonObject; readonly strict?: boolean } }>;
      readonly tool_choice?: "auto" | "none" | "required" | { readonly type: "function"; readonly function: { readonly name: string } };
      readonly parallel_tool_calls?: boolean;
      readonly response_format?: { readonly type: "text" | "json_object" } | { readonly type: "json_schema"; readonly json_schema: { readonly name: string; readonly schema: JsonObject; readonly strict?: boolean } };
      readonly temperature?: number; readonly top_p?: number; readonly max_tokens?: number; readonly max_completion_tokens?: number;
      readonly stop?: string | ReadonlyArray<string>; readonly seed?: number; readonly frequency_penalty?: number; readonly presence_penalty?: number;
      readonly reasoning_effort?: ReasoningEffort; readonly logprobs?: boolean; readonly top_logprobs?: number; readonly n?: number;
      readonly stream?: false;
      /** Any other Chat Completions field passes through (dropped with a warning where the target lacks it, 04 §5.3). */
      readonly [param: string]: unknown;
    }
    /** What Ket adds to an inference result (not part of the OpenAI shape). */
    interface InferenceMeta { readonly requestId: string; readonly model: string; readonly provider: string; readonly costMicros: number; readonly droppedParams: ReadonlyArray<string>; readonly clampedParams: ReadonlyArray<string> }
    interface ChatCompletion {
      readonly id: string; readonly object: "chat.completion"; readonly created: number; readonly model: string;
      readonly choices: ReadonlyArray<{
        readonly index: number;
        readonly message: { readonly role: "assistant"; readonly content: string | null; readonly refusal?: string | null; readonly tool_calls?: ReadonlyArray<ChatToolCall>; readonly reasoning?: string | null };
        readonly finish_reason: "stop" | "length" | "tool_calls" | "content_filter" | null;
        readonly logprobs?: JsonValue;
      }>;
      readonly usage: { readonly prompt_tokens: number; readonly completion_tokens: number; readonly total_tokens: number;
                        readonly prompt_tokens_details?: { readonly cached_tokens?: number }; readonly completion_tokens_details?: { readonly reasoning_tokens?: number } };
      readonly ket: InferenceMeta;
    }
    interface EmbeddingRequest { readonly input: string | ReadonlyArray<string>; readonly dimensions?: number; readonly encoding_format?: "float"; readonly [param: string]: unknown }
    interface EmbeddingResult {
      readonly object: "list"; readonly model: string;
      readonly data: ReadonlyArray<{ readonly object: "embedding"; readonly index: number; readonly embedding: ReadonlyArray<number> }>;
      readonly usage: { readonly prompt_tokens: number; readonly total_tokens: number };
      readonly ket: InferenceMeta;
    }

    // ───────── Registries ─────────
    /** The five adapters (04 §4.2). Providers themselves are registry data (baseUrl, apiKey, apiType), not an enum of vendors. */
    type AiApiType = "openrouter" | "anthropic" | "google" | "openai" | "custom";
    /** Interned per invocation: ctx.models("x") === ctx.models("x"). Identity does not hold across invocations. */
    interface ModelRef {
      readonly alias: ModelAlias | null;   // null for raw passthrough models
      /** "$$ket:alias=<alias>" for alias refs (resolved by the AI proxy at use time, R-27), "raw:<provider>/<model>" for raw models */
      readonly id: string;
      /** the model the alias points to right now ("mdl_…"); informational, never needed to route */
      readonly resolvedId: string;
      readonly provider: string;           // provider slug in the registry (04 §4.1)
      readonly apiType: AiApiType; readonly model: string;
      /** Usage description set in the dashboard; what forDeciding() feeds the decision model. */
      readonly usageDescription: string | null;
      readonly tags: ReadonlyArray<string>; readonly contextWindow: number;
      readonly pricing: { readonly inputPerMTokMicros: number; readonly outputPerMTokMicros: number };
      /** Benchmark data (R-35, 16 §13; planned, #318). Always present; leaves undefined when unlinked. */
      readonly benchmarks: ModelBenchmarks;
      /** Capabilities from the catalog plus Artificial Analysis (R-35; planned, #318). */
      readonly properties: ModelProperties;
      /** The targets (provider endpoints) this model or alias routes to, with provider data (R-35; planned, #318). */
      readonly targets: RankedList<TargetRef>;
    }
    // ── Benchmarks and provider data (R-35, 16 §13; planned: absent until built) ──
    /** Dotted path below an item, e.g. "benchmarks.artificialAnalysis.generic.intelligence", "provider.best.ttftMs", "measured.latencyMs". */
    type MetricPath = string;
    interface BenchmarkSource {
      readonly name: "artificialAnalysis" | "openRouter" | "ket" | "measured";
      readonly url: string | null; readonly version: string | null; readonly fetchedAt: string | null; readonly stale: boolean;
    }
    /** Always present; every leaf is undefined when the model is not linked, the source lacks the value or the install's tier does not include it. */
    interface AaModelBenchmarks {
      readonly linked: boolean; readonly source: BenchmarkSource;
      /** The effort of the linked entry that answered (closest to the request's effort). */
      readonly effort: ReasoningEffort | null;
      readonly generic: {
        readonly intelligence?: number; readonly costPerTask?: number; readonly costToRunIndex?: number;
        readonly outputSpeed?: number; readonly ttftMs?: number; readonly timeToFirstAnswerTokenMs?: number; readonly timePerTaskMs?: number;
        readonly priceInputPerMTok?: number; readonly priceOutputPerMTok?: number; readonly priceBlendedPerMTok?: number;
      };
      readonly topic: {
        readonly legal?: number; readonly financeAndAccounting?: number; readonly strategyAndOps?: number;
        readonly healthcareAndMedical?: number; readonly engineering?: number; readonly economics?: number;
      };
      /** Every named benchmark the tier includes, by AA field key (e.g. aa_briefcase_elo). */
      readonly benches: Readonly<Record<string, number>>;
      /** A named benchmark by AA field key or display name ("AA-Briefcase v1.1"). */
      bench(name: string): number | undefined;
    }
    interface OpenRouterModelBenchmarks {
      readonly linked: boolean; readonly source: BenchmarkSource;
      /** Rank in OpenRouter's daily token rankings (needs an OpenRouter key). */
      readonly popularityRank?: number; readonly weeklyTokens?: number;
      /** Artificial Analysis scores relayed by OpenRouter; used only when the org has no AA install. */
      readonly artificialAnalysis: { readonly intelligence?: number };
    }
    /** A Ket eval published as a benchmark (16 §13.4). */
    interface KetBenchmark { readonly value: number; readonly n: number; readonly runId: string | null; readonly at: string }
    interface ModelBenchmarks {
      readonly artificialAnalysis: AaModelBenchmarks;
      readonly openRouter: OpenRouterModelBenchmarks;
      readonly ket: Readonly<Record<string, KetBenchmark | undefined>>;
      /** Value at a path below benchmarks, e.g. "artificialAnalysis.generic.intelligence"; undefined when missing. */
      get(path: MetricPath): number | undefined;
    }
    interface ModelProperties {
      readonly vision: boolean; readonly visionVideo: boolean; readonly document: boolean; readonly audio: boolean;
      readonly thinking: boolean; readonly thinkingEffort: ReadonlyArray<ReasoningEffort>; readonly tools: boolean; readonly jsonSchema: boolean;
      readonly contextWindow: number;
      readonly artificialAnalysis: {
        readonly openSource?: boolean; readonly creator?: string; readonly releaseDate?: string;
        readonly parametersTotal?: number; readonly parametersActive?: number;
        /** The creator's country (AA Pro); all false when unknown. */
        readonly country: { readonly code?: string; readonly us: boolean; readonly china: boolean; readonly eu: boolean; readonly other: boolean };
      };
    }
    /** Live provider stats of one endpoint (provider × model) from one source; leaves undefined when absent. */
    interface ProviderMetrics {
      readonly outputSpeed?: number; readonly ttftMs?: number; readonly latencyMs?: number; readonly uptime?: number; readonly errorRate?: number;
      readonly priceInputPerMTok?: number; readonly priceOutputPerMTok?: number; readonly contextWindow?: number; readonly quantization?: string;
      readonly samples?: number; readonly source: BenchmarkSource;
    }
    interface ProviderRef {
      readonly slug: string; readonly apiType: AiApiType;
      readonly measured: ProviderMetrics; readonly openRouter: ProviderMetrics; readonly artificialAnalysis: ProviderMetrics;
      /** Per metric: Ket-measured with enough samples, else OpenRouter, else Artificial Analysis; price and context from the catalog (16 §13.5). */
      readonly best: ProviderMetrics & { readonly sources: Readonly<Record<string, BenchmarkSource["name"]>> };
    }
    /** One target (provider endpoint) of a model or alias. `ref` pins exactly this target when returned from a pick hook. */
    interface TargetRef { readonly ref: ModelRef; readonly provider: ProviderRef; readonly upstreamModel: string; readonly weight: number; readonly health: number }
    /** An array with metric helpers. sortBy puts items without the value last; dir defaults to the metric's better direction. */
    interface RankedList<T> extends ReadonlyArray<T> { sortBy(path: MetricPath, dir?: "asc" | "desc"): T[] }
    interface SearchEngineInfo {
      readonly slug: string; readonly kind: string; readonly label: string; readonly capabilities: ReadonlyArray<string>;
      readonly measured: { readonly latencyMs?: number; readonly speed?: number; readonly successRate?: number; readonly costMicros?: number; readonly results?: number; readonly tokens?: number; readonly searches: number };
      /** artificialAnalysis is always present and empty: AA publishes its search index on its website only. */
      readonly benchmarks: { readonly artificialAnalysis: { readonly accuracy?: number; readonly costPerTask?: number; readonly timePerTaskMs?: number }; readonly ket: Readonly<Record<string, KetBenchmark | undefined>> };
    }
    /** The search engine pick (16 §14): a slug, an ordered chain, or either with disableFallbacks. */
    type SearchEnginePick = string | ReadonlyArray<string> | { engine: string; disableFallbacks?: boolean } | { chain: ReadonlyArray<string>; disableFallbacks?: boolean } | undefined;
    interface BenchmarksApi {
      /** Items no other item beats on both metrics ("attractive quadrant"); items missing either value are left out. */
      paretoFront<T>(items: ReadonlyArray<T>, x: MetricPath, y: MetricPath): T[];
      /** A weighted blend of one provider metric over its sources, e.g. {measured: 0.7, openRouter: 0.3}. */
      blend(target: TargetRef, metric: keyof ProviderMetrics, weights: Partial<Record<BenchmarkSource["name"], number>>): number | undefined;
      readonly artificialAnalysis: {
        /** Pareto front of the env's models (or `models`) on two paths relative to benchmarks.artificialAnalysis, e.g. ("generic.intelligence", "generic.costPerTask"). */
        attractiveQuadrant(x: MetricPath, y: MetricPath, models?: ReadonlyArray<ModelRef>): ModelRef[];
      };
    }
    /** Aliases that have a usageDescription, plus a prompt-ready rendering (alias, description, cost tier, latency tier, capabilities). */
    interface DecidingSet { readonly models: ReadonlyArray<ModelRef>; format(): string }
    /** Callable: ctx.models("cheaper"). Returns the same object for the same alias within an invocation (=== works). */
    interface ModelRegistry {
      (alias: ModelAlias): ModelRef;   // throws KetError("unknown_model")
      forDeciding(filter?: { aliases?: ReadonlyArray<ModelAlias>; tags?: ReadonlyArray<string>; requires?: ReadonlyArray<"tools" | "vision" | "reasoning"> }): DecidingSet;
      list(): ModelRef[];
      has(alias: string): boolean;
      // Array helpers over list() (R-35, 16 §13.6; planned, #318); sort returns a new array.
      sort(compare: (a: ModelRef, b: ModelRef) => number): ModelRef[];
      sortBy(path: MetricPath, dir?: "asc" | "desc"): ModelRef[];
      filter(pred: (m: ModelRef) => boolean): ModelRef[];
      find(pred: (m: ModelRef) => boolean): ModelRef | undefined;
      map<U>(fn: (m: ModelRef) => U): U[];
      readonly length: number;
      [Symbol.iterator](): Iterator<ModelRef>;
    }
    /** Callable: ctx.clients("server") returns the slug (throws KetError("unknown_client") on typos), so === works. */
    interface ClientRegistry { (slug: ClientSlug): ClientSlug; list(): ClientSlug[] }

    // ───────── Users & KV ─────────
    interface Device { readonly id: string; readonly os: string | null; readonly osVersion: string | null; readonly browser: string | null;
                       readonly deviceType: DeviceType; readonly lastSeenAt: EpochMs }
    type OsName = Open<"android" | "ios" | "win32" | "macos" | "linux" | "chromeos" | "windows_phone" | "server" | "unknown">;
    /** One platform of a user (02 §9.7): an OS name with its type, last use and the latest client seen on it. */
    interface UserOs { readonly name: OsName; readonly type: "mobile" | "desktop" | "server" | "other"; readonly lastUse: EpochMs;
                       readonly firstUse: EpochMs; readonly eventCount: number; readonly osVersion: string | null;
                       readonly associatedClient: { readonly kind: "browser" | "app" | "server" | "unknown"; readonly lib: string | null;
                                                    readonly libVersion: string | null; readonly browser: string | null;
                                                    readonly browserVersion: string | null; readonly appVersion: string | null;
                                                    readonly deviceModel: string | null } }
    type UserRef = User | { readonly id: string } | { readonly appId: string };
    interface User {
      readonly id: string;                       // usr_… (derivable, always synchronous)
      readonly appId: string | null;             // customer's user id (always synchronous)
      readonly anonymousId: string | null;
      /** True when the triggering request carried a valid Ket user token (01 §4.7) or came from an sk key / server path.
       *  False = the identity was only claimed by a public-key client and may be spoofed. */
      readonly verified: boolean;
      readonly createdAt: EpochMs;               // first seen by Ket (not the app's signup date; that is props.creation_date if the app sends it)
      readonly identifiedAt: EpochMs | null;
      readonly lastSeenAt: EpochMs;
      readonly props: Readonly<UserProps>;       // customer properties, verbatim keys ({} when propsLoaded is false)
      readonly propsLoaded: boolean;             // false when the profile was not ready within the prefetch wait (5 ms)
      readonly devices: ReadonlyArray<Device>;   // most recent 10
      /** The user's platforms, one per OS name, latest use first. Replaces the scalar OS of the profile (users.get `os`);
       *  loaded with the profile, [] when propsLoaded is false. */
      readonly os: ReadonlyArray<UserOs>;
      readonly kv: UserKV;
      inCohort(key: CohortKey): Promise<boolean>;
      eventCount(name: EventName, opts?: { sinceMs?: EpochMs }): Promise<number>;
      setProps(set: Partial<UserProps>, opts?: { once?: boolean }): Promise<void>;   // needs users:"write"
      unsetProps(keys: ReadonlyArray<string>): Promise<void>;
    }
    /** The user as seen inside a hook: adds prefetched counts, spending and the flag/offer state helpers (05 §10).
     *  All per-user data lives here, never on ctx itself (OD-04). */
    interface HookUser extends User {
      /** Event counts for the triggering event and every name in prefetch.eventCounts; other names are absent (use eventCount()). */
      readonly counts: Readonly<Record<string, number>>;
      /** This user's AI spending (04 §10.1), read from the user's shard counters with the snapshot; zeros when the user has none. */
      readonly spending: UsageWindows;
      readonly flags: UserFlags;
      readonly offers: UserOffers;
    }
    type KvVal<K extends string> = K extends keyof UserKvShape ? UserKvShape[K] : JsonValue;
    /** User Store (code name UserKV, OD-18): Ket-owned per-user KV. Writes are serialized at the user's shard owner; acked writes may be lost within a ≤50 ms flush window on node crash.
     *  Keys starting with "$" are reserved for Ket ($flags. $offer. $exp. $iam. $inbox) and throw KetError("invalid_input", {reason:"reserved_key"}).
     *  Every write carries an idempotency key (invocation.idempotencyKey + call sequence) so a replayed invocation's writes are no-ops:
     *  KV writes are effectively once per triggering event uuid (§6.3). */
    interface UserKV {
      get<K extends string>(key: K): Promise<KvVal<K> | undefined>;
      getMany<K extends string>(keys: ReadonlyArray<K>): Promise<{ [P in K]?: KvVal<P> }>;
      /** Updater form runs a CAS loop (≤5 tries, then KetError "conflict"). Returns the stored value. */
      set<K extends string>(key: K, value: KvVal<K> | ((old: KvVal<K> | undefined) => KvVal<K>), opts?: { ttlMs?: number }): Promise<KvVal<K>>;
      incr(key: string, by?: number): Promise<number>;
      delete(key: string): Promise<void>;
    }

    // ───────── Events ─────────
    interface KetEvent<N extends string = string> {
      readonly id: string; readonly name: N; readonly ts: EpochMs; readonly receivedAt: EpochMs;
      readonly props: Readonly<EventProps<N>>;
      readonly sessionId: string | null; readonly deviceId: string | null;
      readonly source: "sdk" | "api" | "script" | "import" | "webhook";
      readonly context: { readonly os?: string; readonly browser?: string; readonly deviceType?: string; readonly country?: string;
                          readonly url?: string; readonly appVersion?: string; readonly locale?: string };
    }
    interface EventContext<N extends string = string> extends BaseContext {
      readonly event: KetEvent<N>;
      readonly client: ClientSlug | null;
      /** Occurrences of this event by ctx.user including this one (0 when no user). Exact: the shard owner increments the
       *  counter and builds ctx with the post-increment value; duplicate event uuids do not re-increment or re-invoke (§6.3). */
      readonly userTriggerCount: number;
    }
    interface TriggerOptions<N extends string> { user?: UserRef | null; props?: EventProps<N>; data?: JsonObject; ts?: EpochMs }
    interface TransformContext extends BaseContext { readonly events: ReadonlyArray<KetEvent> }
    interface TransformResult { drop?: ReadonlyArray<string>; set?: { [eventId: string]: JsonObject } }
    interface EventsApi {
      event<N extends EventName>(name: N): { get trigger(): HookPoint<EventContext<N>>; set trigger(h: HookSlot<EventContext<N>>) };
      /** Batch transform before storage. */
      get transform(): HookPoint<TransformContext>; set transform(h: HookSlot<TransformContext, TransformResult | void>);
      /** Record a server-side event and run its hooks. Passing a ctx copies ctx.user and forwards ctx.toJSON() as data. */
      trigger<N extends EventName>(name: N, from?: BaseContext | TriggerOptions<N>): Promise<{ id: string }>;
    }

    interface UserLifecycleContext extends BaseContext { readonly user: HookUser }
    interface MergeContext extends BaseContext { readonly user: HookUser; readonly mergedFrom: { readonly id: string; readonly anonymousId: string | null } }
    interface UserDeletedContext extends BaseContext { readonly user: null; readonly deleted: { readonly id: string; readonly appId: string | null; readonly dsrId: string } }
    interface UsersApi {
      get created(): HookPoint<UserLifecycleContext>; set created(h: HookSlot<UserLifecycleContext>);
      get identified(): HookPoint<UserLifecycleContext>; set identified(h: HookSlot<UserLifecycleContext>);
      get merged(): HookPoint<MergeContext>; set merged(h: HookSlot<MergeContext>);
      get deleted(): HookPoint<UserDeletedContext>; set deleted(h: HookSlot<UserDeletedContext>);
      get(ref: UserRef): Promise<User | null>;
    }
    interface SessionContext extends BaseContext { readonly session: { readonly id: string; readonly startedAt: EpochMs; readonly endedAt: EpochMs; readonly events: number; readonly entryUrl: string | null } }
    interface SessionsApi { get ended(): HookPoint<SessionContext>; set ended(h: HookSlot<SessionContext>) }
    interface CohortContext extends BaseContext { readonly user: HookUser; readonly cohort: { readonly key: string; readonly id: string } }
    interface CohortsApi {
      cohort(key: CohortKey): {
        get entered(): HookPoint<CohortContext>; set entered(h: HookSlot<CohortContext>);
        get left(): HookPoint<CohortContext>; set left(h: HookSlot<CohortContext>);
      };
    }

    // ───────── Crash ─────────
    /** Field names follow the Sentry event schema (06 §2.2) so Sentry-SDK payloads map 1:1. */
    interface StackFrame { readonly function: string | null; readonly filename: string | null; readonly module: string | null; readonly lineno: number | null; readonly colno: number | null; readonly inApp: boolean }
    interface CrashException { readonly type: string; readonly value: string; readonly frames: ReadonlyArray<StackFrame> /* outermost last */ }
    interface CrashContext extends BaseContext {
      /** Slug of the client the crash came from (key-bound client wins; a pk cannot claim "server", 06 §2.11). */
      readonly client: ClientSlug | null;
      readonly crash: {
        readonly id: string; readonly ts: EpochMs; readonly release: string | null; readonly platform: PlatformKey;
        readonly level: "debug" | "info" | "warning" | "error" | "fatal"; readonly handled: boolean;
        readonly exceptions: ReadonlyArray<CrashException>;
        readonly tags: Readonly<Record<string, string>>; readonly fingerprint: ReadonlyArray<string>;
        readonly breadcrumbs: ReadonlyArray<{ readonly ts: EpochMs; readonly category: string; readonly message: string }>;
        /** Human-readable rendering (the `.txt` export's format), PII-scrubbed, ≤ 256 KiB. */
        readonly fullContent: string;
        readonly symbolicated: "none" | "ok" | "partial" | "missing" | "failed";
        readonly attachments: ReadonlyArray<{ readonly id: string; readonly name: string; readonly size: number; readonly contentType: string; read(): Promise<ArrayBuffer> }>;
      };
      readonly issue: { readonly id: string; readonly shortId: string /* "WEB-123" */; readonly title: string; readonly priority: Priority;
                        readonly status: "unresolved" | "resolved" | "ignored";
                        readonly isNew: boolean; readonly isRegression: boolean;
                        /** First occurrence of this issue in ctx.crash.release. */
                        readonly newInRelease: boolean;
                        readonly occurrences24h: number; readonly users24h: number /* approximate, shard counters */; readonly firstSeenAt: EpochMs };
      /** 1 = lowest, 5 = most urgent. Effect crash.set_priority. */
      setPriority(p: Priority): void;
      /** ≤ 10 tags per invocation. Effect crash.add_tags. */
      addTags(tags: Record<string, string>): void;
      /** mem_… or member email; unknown member → ignored + log line. Effect crash.assign. */
      assign(member: string): void;
      /** Mark the issue ignored. Effect crash.ignore. */
      ignore(opts?: { untilMs?: EpochMs }): void;
      /** Built-in alert rules skip this occurrence (the script alerts on its own). Effect crash.skip_alerts. */
      skipAlerts(): void;
    }
    type Priority = 1 | 2 | 3 | 4 | 5;
    interface BeforeGroupContext extends CrashContext { setFingerprint(parts: ReadonlyArray<string>): void }
    interface CrashApi {
      get report(): HookPoint<CrashContext>; set report(h: HookSlot<CrashContext>);
      get issueCreated(): HookPoint<CrashContext>; set issueCreated(h: HookSlot<CrashContext>);
      get regressed(): HookPoint<CrashContext>; set regressed(h: HookSlot<CrashContext>);
      get beforeGroup(): HookPoint<BeforeGroupContext>; set beforeGroup(h: HookSlot<BeforeGroupContext>);
    }

    // ───────── Feedback ─────────
    interface FeedbackContext extends BaseContext {
      readonly client: ClientSlug | null;
      readonly feedback: { readonly id: string; readonly text: string | null; readonly rating: number | null; readonly category: string | null;
                           readonly sentiment: { readonly value: string; readonly label: string; readonly score: number } | null;
                           readonly source: FeedbackSource; readonly url: string | null; readonly aiConversationId: string | null };
      readonly sentimentOptions: ReadonlyArray<{ readonly value: string; readonly label: string; readonly icon: string | null; readonly score: number }>;
      setCategory(c: string): void; addTags(tags: ReadonlyArray<string>): void; setSentiment(value: string): void;
    }
    interface SurveyContext extends BaseContext { readonly survey: { readonly id: string; readonly key: string }; readonly answers: Readonly<JsonObject> }
    interface FeedbackApi {
      get submitted(): HookPoint<FeedbackContext>; set submitted(h: HookSlot<FeedbackContext>);
      get surveyResponse(): HookPoint<SurveyContext>; set surveyResponse(h: HookSlot<SurveyContext>);
    }

    // ───────── KRM (26 §15.3): triggers fired after the change commits, never on ingest ─────────
    interface KrmMonitorView {
      readonly id: string; readonly name: string; readonly state: Monitor["state"]; readonly labels: Readonly<Record<string, string>>;
      readonly os: string | null; readonly arch: string | null; readonly hostname: string | null; readonly version: string | null;
      readonly lastSeenAt: EpochMs | null;
    }
    interface KrmStatusContext extends BaseContext {
      readonly monitor: KrmMonitorView; readonly state: Monitor["state"]; readonly previous: Monitor["state"]; readonly reason: string | null;
    }
    interface KrmCheckContext extends BaseContext {
      readonly monitor: KrmMonitorView;
      readonly check: { readonly name: string; readonly kind: string | null; readonly up: boolean; readonly previous: boolean | null; readonly message: string | null };
    }
    interface KrmConfigContext extends BaseContext {
      readonly monitor: KrmMonitorView; readonly version: number; readonly ok: boolean; readonly error: string | null;
    }
    interface KrmApi {
      get statusChanged(): HookPoint<KrmStatusContext>; set statusChanged(h: HookSlot<KrmStatusContext>);
      get checkChanged(): HookPoint<KrmCheckContext>; set checkChanged(h: HookSlot<KrmCheckContext>);
      get configApplied(): HookPoint<KrmConfigContext>; set configApplied(h: HookSlot<KrmConfigContext>);
    }

    // ───────── Railway (27 §18): utils.railway and the railway.* hook families ─────────
    interface RailwayServiceView {
      readonly id: string; readonly name: string | null; readonly project: string | null; readonly environment: string | null;
      readonly own: boolean;               // Ket's own service
    }
    interface RailwayReplicaContext extends BaseContext {
      readonly service: RailwayServiceView;
      readonly change: "appeared" | "status" | "retired" | "joined" | "left";
      readonly previous: RailwayReplicaStatus | null;
      readonly replica: Readonly<Omit<RailwayReplica, "status">> & { readonly status: RailwayReplicaStatus | null };
    }
    interface RailwayScaleContext extends BaseContext {
      readonly service: RailwayServiceView; readonly source: "manual" | "autoscale";
      readonly change: Readonly<RailwayScaleChange>;
    }
    interface RailwayHooksApi {
      /** Hook railway.deployChanged (logged on failure; the annotation and webhook events are written first). */
      get deployChanged(): HookPoint<RailwayDeployContext>; set deployChanged(h: HookSlot<RailwayDeployContext>);
      get replicasChanged(): HookPoint<RailwayReplicaContext>; set replicasChanged(h: HookSlot<RailwayReplicaContext>);
      get scaleApplied(): HookPoint<RailwayScaleContext>; set scaleApplied(h: HookSlot<RailwayScaleContext>);
    }

    // ───────── Cloudflare (28 §18): utils.cloudflare and the cloudflare.* hook families ─────────
    /** ctx of cloudflare.workerException: one uncaught exception of a worker, once, whichever path delivered it first. */
    interface CloudflareExceptionContext extends BaseContext {
      readonly worker: string | null; readonly version: string | null;     // the script name and version id
      readonly rayId: string | null;       // 16 hex digits, without the data center
      readonly exception: { readonly name: string; readonly message: string; readonly stack: string | null };
      readonly requestId: string | null;   // the linked Ket request (`req_…`), when its trace was kept
      readonly traceId: string | null; readonly spanId: string | null;
      /** otlp: a Worker trace or log; logpush: a Workers Trace Events row; tail: the Tail Worker. */
      readonly source: "otlp" | "logpush" | "tail"; readonly at: EpochMs;
    }
    /** ctx of cloudflare.deployChanged: a tracked worker has a new active deployment. */
    interface CloudflareDeployContext extends BaseContext {
      readonly worker: string; readonly accountId: string;
      /** The Cloudflare install (`int_…`) that saw it. */
      readonly integrationId: string;
      readonly deployment: {
        readonly id: string; readonly versionId: string | null; readonly previousVersionId: string | null;
        readonly versions: ReadonlyArray<{ readonly id: string; readonly percentage: number }>;   // more than one: a gradual rollout
        readonly message: string | null; readonly author: string | null; readonly trigger: string | null; readonly at: EpochMs;
      };
    }
    /** ctx of cloudflare.deliveryChanged: data from Cloudflare stopped, came back, or Cloudflare reports an error. */
    interface CloudflareDeliveryContext extends BaseContext {
      readonly kind: "destination" | "logpush_job"; readonly id: string; readonly name: string;
      readonly signal: "traces" | "logs" | null;   // of a destination
      readonly dataset: string | null;             // of a Logpush job
      /** export_removed: a deploy without the wrangler setting took the destination off its worker. */
      readonly change: "silent" | "failing" | "export_removed" | "recovered";
      readonly previous: string; readonly reason: string | null; readonly at: EpochMs;
    }
    interface CloudflareHooksApi {
      /** Hook cloudflare.workerException: open an issue, page someone, or skip a known error. */
      get workerException(): HookPoint<CloudflareExceptionContext>; set workerException(h: HookSlot<CloudflareExceptionContext>);
      /** Hook cloudflare.deployChanged: also fires for a rollback and for each step of a gradual rollout. */
      get deployChanged(): HookPoint<CloudflareDeployContext>; set deployChanged(h: HookSlot<CloudflareDeployContext>);
      /** Hook cloudflare.deliveryChanged: the place to tell someone that traces, logs or a Logpush job stopped arriving. */
      get deliveryChanged(): HookPoint<CloudflareDeliveryContext>; set deliveryChanged(h: HookSlot<CloudflareDeliveryContext>);
    }

    // ───────── AI ─────────
    interface AiContentPart { readonly type: "text" | "image" | "file" | "tool_use" | "tool_result"; readonly text?: string; readonly [k: string]: JsonValue | undefined }
    interface AiMessage { readonly role: "system" | "user" | "assistant" | "tool"; readonly content: string | ReadonlyArray<AiContentPart>; readonly name?: string }
    /** Superset across providers. Each target clamps to the levels its model supports (e.g. Anthropic: none/minimal → low). */
    type ReasoningEffort = "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";
    interface Usage { readonly tokens: number; readonly inputTokens: number; readonly outputTokens: number;
                      readonly cacheReadTokens: number; readonly cacheWriteTokens: number; readonly costMicros: number; readonly requests: number }
    type UsageWindows = { readonly [W in WindowUnit]: Usage }
    /** AI log level for one request (04 §12, OD-55): none = no row body, metadata = the admin default out of the box, full = bodies. */
    type AiLogMode = "none" | "metadata" | "full";
    interface Conversation {
      readonly id: string;                   // cnv_… (Ket id)
      readonly externalId: string;           // app-supplied conversation id (ket-conversation-id header / metadata)
      /** Messages in the conversation as of this request: the request's messages[] length for stateless APIs,
       *  the stored cumulative count for stateful ones (previous_response_id). */
      readonly length: number;
      readonly turns: number;                // proxied requests in this conversation, including this one
      /** Cumulative: up to the previous request in sync hooks that run before routing, including this request in
       *  ai.onResponse and every .background variant (04 §9.3). */
      readonly usage: Usage;
      readonly model: ModelRef | null;       // current sticky override (null = none)
      readonly reasoningEffort: ReasoningEffort | null;   // current sticky override
      readonly startedAt: EpochMs; readonly lastMessageAt: EpochMs;
      /** How the proxy recognised it: an explicit id (session_id, x-session-id, ket-conversation-id), a cache key
       *  (ket-cache-key, prompt_cache_key) or its opening messages (history). */
      readonly identifiedBy: "explicit" | "cache_key" | "history";
      /** false when "Store conversations" is off (env, key or ket-store-conversation): no row or history is kept;
       *  the state lives in proxy memory for 30 idle minutes (shared by every node), so overrides last that long,
       *  and ai.conversation.ended never fires (04 §9). */
      readonly stored: boolean;
      messages(opts?: { last?: number }): Promise<AiMessage[]>;   // only if body logging is on
      /** Sticky override. From a sync hook that runs before routing (newMessage, started, initialPickModel) it also applies to this
       *  request; from any other hook it applies from the next request. Effect ai.conversation.set_model; changes prompt-cache key (provider+model). */
      setModel(m: ModelRef | ModelAlias): void;
      /** Owner's spelling kept. Effect ai.conversation.set_model_reasoning_effort. */
      setModelReasoningEffort(e: ReasoningEffort | null): void;
      /** Effect ai.conversation.set_metadata. */
      setMetadata(key: string, value: string): void;
      /** Drop model + effort overrides. Effect ai.conversation.clear_overrides. */
      clearOverrides(): void;
    }
    interface AiRequest {
      readonly id: string;                              // air_…
      readonly api: AiClientFormat;
      readonly kind: AiModelKind;                       // "chat" unless the request hit a non-chat endpoint (04 §24)
      readonly rawModel: string;                        // as sent by the app
      readonly messages: ReadonlyArray<AiMessage>;      // [] unless hook({needs:["messages"]}); then last 20 / 64 KB; full via conversation.messages()
      readonly lastUserMessage: string | null;          // truncated to 4 KB; default smartDecide input. For non-chat kinds: the prompt, input text or query
      readonly params: { readonly temperature?: number; readonly maxTokens?: number; readonly reasoningEffort?: ReasoningEffort; readonly tools: number; readonly stream: boolean };
      readonly hasImages: boolean;
      readonly metadata: Readonly<Record<string, string>>;
      readonly estimatedInputTokens: number;
    }
    interface AiRequestContext extends BaseContext {
      readonly request: AiRequest;
      /** The requested model resolved to an alias, or null if the app named a raw provider model. */
      readonly requestedModel: ModelRef | null;
      readonly conversation: Conversation | null;   // null when the request carries no conversation id
      /** Spending of the whole environment (OD-04). This user's spending is ctx.user.spending; key and alias spend come from Op ai.spend.query. */
      readonly spending: UsageWindows;
      readonly virtualKey: { readonly id: string; readonly name: string } | null;
      /** Effect ai.set_params. Params a target does not support are dropped and reported (04 §5.3). */
      setParams(p: { temperature?: number; maxTokens?: number; reasoningEffort?: ReasoningEffort }): void;
      /** Request tag (ai_requests.tags). Effect ai.tag. */
      tag(key: string, value: string): void;
      /** Log level for this request, over the admin-set env default (OD-55). Effect ai.set_log_mode. End-user opt-out still wins (04 §12.1). */
      logMode(mode: AiLogMode): void;
      /** What happens when the app's client disconnects mid-stream: "cancel" (default) or "drain" (OD-61, 04 §3.6). Effect ai.set_abort_behavior. */
      setAbortBehavior(b: "cancel" | "drain"): void;
      /** Targets of the requested model or alias, with provider data (R-35, 16 §13.6; planned, #318). */
      readonly targets: RankedList<TargetRef>;
      /** Pareto fronts and blends over benchmark data (R-35; planned, #318). */
      readonly benchmarks: BenchmarksApi;
    }
    interface BeforeSendContext extends AiRequestContext {
      readonly model: ModelRef;                         // chosen so far
      setMessages(m: ReadonlyArray<AiMessage>): void;   // effect ai.set_messages
      addFallback(m: ModelRef | ModelAlias): void;      // effect ai.add_fallback
      block(opts: { status?: 400 | 403 | 429; message: string }): void;   // effect ai.block
    }
    interface AiErrorContext extends AiRequestContext { readonly model: ModelRef; readonly error: { readonly status: number; readonly code: string; readonly provider: string; readonly apiType: AiApiType; readonly attempt: number } }
    interface AiResponseContext extends AiRequestContext {
      readonly model: ModelRef;
      readonly response: { readonly status: number; readonly finishReason: string | null; readonly usage: Usage; readonly latencyMs: number; readonly ttftMs: number | null;
                           readonly cacheHit: boolean; text(): Promise<string | null> /* null when body logging off */;
                           /** message transforms that changed the prompt (04 §25.3), e.g. ["middle-out"] */
                           readonly transformsApplied: ReadonlyArray<string> };
    }
    interface ConversationContext extends AiRequestContext { readonly conversation: Conversation }
    /** ai.onRequest.resolveAlias (04 §7.3b, R-27): the AI request plus the alias of the "$$ket:alias=<alias>" placeholder stage 4b resolves. */
    interface ResolveAliasContext extends AiRequestContext { readonly alias: ModelAlias }
    /** A satisfaction estimate was written (04 §13.3): `score` is P(positive), `signals` the model inputs present. */
    interface SatisfactionContext extends BaseContext {
      readonly conversationId: string; readonly messageId: string; readonly score: number; readonly signals: Readonly<JsonObject>;
      readonly stage: "final" | "updated"; readonly predictedValue: string | null; readonly predictedRating: number;
      readonly confidence: number; readonly modelVersion: string; readonly topFactors: Readonly<Record<string, number>>;
      /** The user's own feedback as a 0..1 score, once given. */
      readonly explicitScore: number | null;
    }
    interface BudgetContext extends BaseContext { readonly budget: { readonly scope: "user" | "env" | "virtual_key"; readonly limitMicros: number; readonly spentMicros: number; readonly window: WindowUnit } }
    /** undefined keeps ctx.requestedModel; an array is a fallback chain tried in order (04 §7.7). */
    type ModelPick = ModelRef | ModelAlias | ReadonlyArray<ModelRef | ModelAlias>
      /** disableFallbacks (R-35, 16 §14; planned, #320): true = only the picked target(s), no retry on other targets; the request fails if they fail. */
      | { model: ModelRef | ModelAlias; disableFallbacks?: boolean } | { chain: ReadonlyArray<ModelRef | ModelAlias>; disableFallbacks?: boolean } | undefined;
    /** Response cache of utils.fetch (R-35, 16 §15). mode "ttl" (default when ttlMs is set) keeps the response ttlMs; mode "http" follows Cache-Control, Expires, ETag/Last-Modified revalidation, Vary and Age, capped by maxTtlMs. Every lifetime is capped at 7 days. */
    interface FetchCacheOptions {
      mode?: "ttl" | "http"; ttlMs?: number; maxTtlMs?: number;
      /** Explicit cache key; required to cache a POST. Default key: method + final URL + the vary request headers. */
      key?: string;
      /** Request header names that are part of the key (in "http" mode the response Vary header adds more). */
      vary?: ReadonlyArray<string>;
      staleWhileRevalidateMs?: number; staleIfErrorMs?: number;
      /** Share the entry with every script of the project in this env (default: this script only). */
      shared?: boolean;
      /** Cache even when the response says no-store or private. */
      force?: boolean;
    }
    /** A raw ModelRef ("raw:<provider>/<model>"), another alias's ModelRef or placeholder (at most 3 hops, then alias_loop), or
     *  undefined: the alias table and the env routing rules resolve the alias. */
    type AliasResolution = ModelRef | string | undefined;
    /** ai.eval.score (04 §15.3): a `script` evaluator scoring an eval run item (runId, itemId) or a sampled live request (onlineEvalId, requestId). */
    interface EvalScoreContext extends BaseContext {
      readonly evaluator: { readonly id: string; readonly slug: string; readonly name: string; readonly config: Readonly<JsonObject> };
      readonly input: { readonly messages?: ReadonlyArray<AiMessage>; readonly variables?: Readonly<JsonObject> };
      readonly inputText: string; readonly output: string; readonly expected: string | null; readonly metadata: Readonly<JsonObject>;
      readonly runId: string | null; readonly onlineEvalId: string | null; readonly itemId: string | null; readonly requestId: string | null; readonly subject: string | null;
    }
    /** A score in 0..1 (passed when ≥ 0.5), a pass/fail boolean, or both with a reason; undefined leaves the item unscored. */
    type EvalScore = number | boolean | { score?: number; passed?: boolean; reason?: string };
    /** A dataset item in Ket's import format (04 §15.3): `input` is one user message, `messages` a whole exchange; prompt `variables`, the `expected` output and free `metadata`. */
    interface DatasetEntry {
      /** The source item's `dsi_…` id (sent to the hook; ignored in what it returns). */
      readonly id?: string;
      readonly input?: string; readonly messages?: ReadonlyArray<AiMessage>; readonly variables?: Readonly<JsonObject>;
      readonly expected?: string | null; readonly metadata?: Readonly<JsonObject>;
    }
    /** dataset.preprocess (04 §15.3): a batch (1–200) of a dataset's entries, from the preprocess dry run or apply of the dataset page or Op ai_eval_datasets.preprocess. */
    interface DatasetPreprocessContext extends BaseContext {
      readonly dataset: { readonly id: string; readonly slug: string; readonly name: string };
      readonly entries: ReadonlyArray<DatasetEntry>;
      /** `dryRun`: the entries come from the dry run's sample and nothing is written. */
      readonly batch: { readonly index: number; readonly size: number; readonly dryRun: boolean };
      /** The `args` the preprocess was started with ({} when none). */
      readonly args: Readonly<JsonObject>;
    }
    /** Model kinds the proxy serves (04 §24.1). */
    type AiModelKind = "chat" | "embedding" | "rerank" | "image" | "video" | "tts" | "stt" | "decision";
    /** The client-facing request shape a request arrived in (04 §2.1, §24). */
    type AiClientFormat = "openai.chat" | "openai.responses" | "anthropic.messages" | "gemini.generate" | "openai.embeddings" | "openai.images"
                        | "openai.speech" | "openai.transcriptions" | "ket.rerank" | "ket.videos" | "ket.decisions";
    // ── custom apiType conversion (04 §4.4): the provider's attached script converts both directions ──
    type AiProviderOperation = "chat" | "embeddings" | "rerank" | "images" | "speech" | "transcription" | "decisions" | "video.submit" | "video.poll" | "video.content";
    /** Body of a conversion: JSON, UTF-8 text, or base64 bytes (inline payloads are capped at 1 MB per call). */
    type AiPayload = JsonValue | { readonly base64: string; readonly contentType: string };
    /** Units for accounting. Omit what the provider does not report; Ket estimates the rest and marks the row usage_estimated (04 §24.1). */
    interface AiUsageReport {
      inputTokens?: number; outputTokens?: number; cacheReadTokens?: number; cacheWriteTokens?: number; reasoningTokens?: number;
      images?: number; audioSecondsIn?: number; audioSecondsOut?: number; videoSeconds?: number; inputChars?: number; searchUnits?: number;
      /** Upstream-reported price in micro-USD; wins over catalog prices. */
      costMicros?: number;
    }
    interface AiUpstreamRequest {
      method?: "GET" | "POST" | "DELETE";
      /** Absolute, or a path relative to the provider's baseUrl (default: baseUrl). */
      url?: string;
      /** Values may contain "{{apiKey}}", substituted after the hook so the key never enters the isolate. */
      headers?: Record<string, string>;
      body?: AiPayload;
    }
    interface AiClientResponse { status?: number; headers?: Record<string, string>; body: AiPayload; usage?: AiUsageReport }
    interface AiStreamEvent { readonly event?: string | null; readonly data?: string; readonly base64?: string }
    interface AiStreamResult {
      emit: ReadonlyArray<{ event?: string; data?: string; base64?: string }>; state?: JsonValue; usage?: AiUsageReport;
      /** The upstream failed mid-stream (emit already holds the client's error event): Ket ends the stream and records it as failed. */
      error?: { code?: string; message?: string };
    }
    interface AiErrorVerdict { action: "retry" | "fallback" | "fatal"; code?: string; retryAfterMs?: number; message?: string }
    interface AiProviderContext extends BaseContext {
      readonly provider: { readonly id: string; readonly slug: string; readonly baseUrl: string; readonly settings: Readonly<JsonObject> };
      readonly operation: AiProviderOperation;
      readonly clientFormat: AiClientFormat;
      readonly model: { readonly kind: AiModelKind; readonly upstreamModel: string };
      /** The client's original request in clientFormat; nothing is translated first. */
      readonly request: { readonly body: AiPayload; readonly stream: boolean; readonly headers: Readonly<Record<string, string>> };
    }
    interface AiUpstreamResponse { readonly status: number; readonly headers: Readonly<Record<string, string>>; readonly body: AiPayload }
    interface AiProviderResponseContext extends AiProviderContext { readonly upstream: AiUpstreamResponse }
    interface AiProviderStreamContext extends AiProviderContext {
      readonly events: ReadonlyArray<AiStreamEvent>;     // coalesced batch of upstream events (04 §4.4)
      readonly state: JsonValue;                         // what the previous call returned; null on the first call; <= 4 KB
      readonly final: boolean;                           // true on the last call, after upstream ended
    }
    /** Hooks of one custom provider (ai.provider(slug)). convertRequest, convertResponse and, when the provider streams, convertStream are
     *  required; convertError is optional. Sync only: a .background registration is a deploy error. Fail closed: errors → 502 provider_script_failed. */
    interface AiProviderHooks {
      get convertRequest(): HookPoint<AiProviderContext>; set convertRequest(h: HookSlot<AiProviderContext, AiUpstreamRequest>);
      get convertResponse(): HookPoint<AiProviderResponseContext>; set convertResponse(h: HookSlot<AiProviderResponseContext, AiClientResponse>);
      get convertStream(): HookPoint<AiProviderStreamContext>; set convertStream(h: HookSlot<AiProviderStreamContext, AiStreamResult>);
      get convertError(): HookPoint<AiProviderResponseContext>; set convertError(h: HookSlot<AiProviderResponseContext, AiErrorVerdict>);
    }
    interface AiPromptResult {
      readonly type: "managed" | "basic"; readonly version: number; readonly versionId: string;
      /** A basic prompt's text; null for a managed one. */
      readonly content: string | null;
      /** A managed prompt's model (alias or provider/model); null for a basic one. */
      readonly model: string | null;
      readonly messages: ReadonlyArray<AiMessage>;
    }
    interface AiApi {
      /** Conversion hooks of the custom provider with this slug (04 §4.4). Ids: ai.provider.convertRequest:<slug>, … */
      provider(slug: string): AiProviderHooks;
      onRequest: {
        get initialPickModel(): HookPoint<AiRequestContext>; set initialPickModel(h: HookSlot<AiRequestContext, ModelPick>);
        /** Stage 4b: resolves a "$$ket:alias=<alias>" placeholder at use time (sync, 20 ms / 200 ms, fail-open, no effects, cacheable with deps). */
        get resolveAlias(): HookPoint<ResolveAliasContext>; set resolveAlias(h: HookSlot<ResolveAliasContext, AliasResolution>);
        get beforeSend(): HookPoint<BeforeSendContext>; set beforeSend(h: HookSlot<BeforeSendContext>);
        get onError(): HookPoint<AiErrorContext>; set onError(h: HookSlot<AiErrorContext, ModelPick>);
      };
      get onResponse(): HookPoint<AiResponseContext>; set onResponse(h: HookSlot<AiResponseContext>);
      conversation: {
        get newMessage(): HookPoint<ConversationContext>; set newMessage(h: HookSlot<ConversationContext>);
        get started(): HookPoint<ConversationContext>; set started(h: HookSlot<ConversationContext>);
        get ended(): HookPoint<ConversationContext>; set ended(h: HookSlot<ConversationContext>);
      };
      get satisfactionEstimated(): HookPoint<SatisfactionContext>; set satisfactionEstimated(h: HookSlot<SatisfactionContext>);
      get budgetExceeded(): HookPoint<BudgetContext>; set budgetExceeded(h: HookSlot<BudgetContext>);
      eval: { get score(): HookPoint<EvalScoreContext>; set score(h: HookSlot<EvalScoreContext, EvalScore | undefined>) }; // ai.eval.score: scores for evaluators of kind script
      /** Return the batch transformed: map, filter (fewer entries) or split (more); undefined keeps it. Errors stop the preprocess. */
      dataset: { get preprocess(): HookPoint<DatasetPreprocessContext>; set preprocess(h: HookSlot<DatasetPreprocessContext, DatasetEntry[] | undefined>) }; // ai.dataset.preprocess: rewrites or drops entries of an eval dataset
      /** The env's models with benchmark data, outside AI request hooks; needs ai: ["decide"] (R-35, 16 §13.6; planned, #318). */
      models(): ModelRegistry;
      /** AI prompts of the project (04 §15.1); needs ai: ["prompts"]. Works whatever the AI request templating setting. */
      prompts: {
        /** The version a label points at in this env (default "production"), or version `version`. A basic prompt gives its
         *  text in `content` (insert it into a system prompt yourself); a managed one its rendered `messages` (with `variables`) and `model`.
         *  Throws KetError("not_found") for an unknown prompt or label. */
        get(slug: string, opts?: { label?: string; version?: number; variables?: JsonObject }): Promise<AiPromptResult>;
      };
      /** Call a model alias through the Ket proxy (logged, counted in spending). Unsupported params are dropped. */
      complete(req: { model: ModelRef | ModelAlias; messages: ReadonlyArray<AiMessage>; maxTokens?: number; temperature?: number; reasoningEffort?: ReasoningEffort; timeoutMs?: number }): Promise<{ text: string; usage: Usage }>;
    }

    // ───────── Flags ─────────
    type FlagVal<K extends string> = K extends keyof FlagMap ? FlagMap[K] : FlagValue;
    type FlagKey = Open<Extract<keyof FlagMap, string>>;
    /** Same shape as the SDK/OFREP result (05 §4.4). */
    interface FlagResult<T = FlagValue> {
      readonly key: string; readonly value: T; readonly variant: string;
      readonly reason: "TARGETING_MATCH" | "SPLIT" | "DEFAULT" | "DISABLED" | "UNVERIFIED" | "ERROR";
      readonly reasonDetail?: "PREREQUISITE_FAILED" | "OVERRIDE" | "TARGET" | "HOOK";
      readonly ruleId?: string; readonly flagVersion: number;
    }
    interface FlagContext<K extends string = string> extends BaseContext {
      readonly flag: { readonly key: K; readonly variants: ReadonlyArray<{ readonly key: string; readonly value: FlagVal<K> }> };
      /** What the rules decided before this hook. */
      readonly result: FlagResult<FlagVal<K>>;
      /** Evaluation context sent with the request (merged over the profile). */
      readonly props: Readonly<JsonObject>;
      readonly client: ClientSlug | null;
    }
    /** ctx.user.flags: per-user overrides stored in the reserved "$flags." KV namespace (bridge op flags.override). */
    interface UserFlags {
      /** The stored override; source names who set it (member:mem_…, api:key_…, script:scv_…). */
      get(key: FlagKey): Promise<{ readonly variant: string; readonly expiresAt: EpochMs | null; readonly source?: string; readonly setAt?: EpochMs } | null>;
      /**
       * Stores a per-user override (Op flags.set_user_override, audited as this script). It is stored either way,
       * but evaluation serves it only while, in this environment:
       * - the flag has `allow_user_overrides` on (off by default; it makes the flag server-evaluated), and
       * - the flag is enabled (a disabled flag serves its off value before overrides are read).
       * Otherwise the invocation log gets a `warn` line saying why, and the build/deploy warn for a literal key.
       */
      set(key: FlagKey, variant: string, opts?: { ttlMs?: number }): Promise<void>;
      clear(key: FlagKey): Promise<void>;
      evaluate<K extends FlagKey>(key: K): Promise<FlagResult<FlagVal<K>>>;
    }
    /** ctx.user.offers: validated grants in the reserved "$offer." namespace (bridge ops offers.grant / offers.revoke). */
    interface UserOffers {
      active(): Promise<Array<{ readonly key: string; readonly value: number | JsonObject; readonly grantedAt: EpochMs; readonly expiresAt: EpochMs | null }>>;
      grant(key: string, opts: { value: number | JsonObject; ttlMs?: number; replace?: boolean }): Promise<"granted" | "exists" | "ineligible">;
      revoke(key: string): Promise<void>;
    }
    interface FlagHandle<K extends string> {
      /** Hook flags.evaluate:<key>: return a variant key to override, undefined to keep ctx.result. */
      get evaluate(): HookPoint<FlagContext<K>>; set evaluate(h: HookSlot<FlagContext<K>, string | undefined>);
      /** Env-level change (needs flags:"write" and allow_script_control on the flag); audited as the script actor;
       *  production may require approval. Bridge op flags.set_state. */
      setState(patch: { enabled?: boolean; rollout?: { ruleId?: string; percent: number }; comment: string }): Promise<void>;
      /** The incremental rollout plan of one rule (rule id, default "$default" = default_serve; 05 §5.1). Writes need
       *  flags:"write", are audited as the script actor and are not allowed from request-path hooks. */
      rollout(ruleId?: string): RolloutHandle;
      /** Schedules a change of this flag's env state at `at` (ISO time; 05 §5.3; bridge op flags.schedule_change);
       *  checked now and again when it applies. Needs flags:"write"; not from request-path hooks. */
      schedule(patch: FlagStatePatch, opts: { at: string; comment?: string; dryRun?: boolean }): Promise<ScheduledChange>;
      /** This flag's scheduled changes (bridge op flags.list_scheduled_changes). */
      scheduledChanges(opts?: { status?: ScheduledChange["status"]; limit?: number; after?: string }): Promise<{ scheduled_changes: ScheduledChange[]; next: string | null }>;
    }
    /** What flags.update sets, plus enabled (snake_case as the Op takes it). */
    interface FlagStatePatch {
      enabled?: boolean;
      off_variant?: string;
      default_serve?: JsonObject;
      rules?: JsonObject[];
      targets?: JsonObject;
      prerequisites?: Array<{ flag: string; variants: string[] }>;
      bucket_by?: string;
      track_exposures?: boolean;
      hook_enabled?: boolean;
      allow_user_overrides?: boolean;
      allow_script_control?: boolean;
    }
    /** Output of the scheduled change ops. */
    interface ScheduledChange {
      readonly id: string;
      readonly key: string;
      readonly env_id: string;
      readonly run_at: string;
      readonly patch: Readonly<FlagStatePatch>;
      readonly status: "pending" | "applied" | "failed" | "cancelled";
      readonly comment: string | null;
      readonly created_by: string;
      readonly applied_at: string | null;
      readonly applied_version: number | null;
      readonly error: string | null;
      readonly cancelled_by: string | null;
    }
    interface ScheduledChangeHandle {
      get(): Promise<ScheduledChange>;
      update(o: { at?: string; patch?: FlagStatePatch; comment?: string }): Promise<ScheduledChange>;
      cancel(comment?: string): Promise<ScheduledChange>;
    }
    /** One guard's evidence from the last check (05 §5.2). */
    interface GuardResult {
      readonly metric: string;
      readonly action: "pause" | "rollback";
      readonly breached: boolean;
      readonly reason?: "relative_increase" | "relative_decrease" | "absolute" | null;
      readonly treatment?: { readonly n: number; readonly mean: number | null };
      readonly control?: { readonly n: number; readonly mean: number | null };
      readonly checks: ReadonlyArray<{ readonly test: string; readonly threshold: number; readonly breached: boolean; readonly lift?: number; readonly bound?: number; readonly value?: number | null; readonly error?: string | null }>;
      readonly error?: string;
    }
    /** 0..100000 (1 = 0.001 %). */
    type RolloutBp = number;
    type RolloutStep = { rollout: RolloutBp; at?: string; after_ms?: number };
    type BusinessHours = { tz: string; days: Array<1 | 2 | 3 | 4 | 5 | 6 | 7>; from: string; to: string };
    /** Stored JSON shape (snake_case), as flags.set_rollout_plan takes it. */
    type RolloutPlanSpec =
      | { mode: "steps"; steps: RolloutStep[]; business_hours?: BusinessHours; split?: Array<[string, number]> }
      | { mode: "linear"; from: RolloutBp; to: RolloutBp; step: number; every_ms: number; start_at?: string; business_hours?: BusinessHours; split?: Array<[string, number]> };
    type RolloutGuard = { metric: string; action: "pause" | "rollback"; max_relative_increase?: number; max_relative_decrease?: number; max_absolute?: number; min_units?: number; event?: string };
    /** Output of flags.get_rollout_plan. */
    interface RolloutPlan {
      readonly id: string;
      readonly key: string;
      readonly rule_id: string;
      readonly plan: RolloutPlanSpec;
      readonly guards: readonly RolloutGuard[];
      readonly status: "active" | "paused" | "halted" | "completed" | "cancelled";
      readonly current_step: number;
      readonly next_at: string | null;
      readonly stepped_at: string | null;
      readonly applied_rollout: RolloutBp | null;
      readonly halt_reason: Readonly<JsonObject> | null;
      readonly started_at: string | null;
      readonly guards_checked_at: string | null;
      readonly guard_results: readonly GuardResult[] | null;
      readonly schedule: ReadonlyArray<{ step: number; rollout: RolloutBp; applied: boolean; due_at: string | null }>;
    }
    interface RolloutHandle {
      get(): Promise<RolloutPlan>;
      /** Replaces the rule's plan; a first step due now is applied at once. dryRun: validate only. */
      set(plan: RolloutPlanSpec, opts?: { guards?: RolloutGuard[]; dryRun?: boolean }): Promise<RolloutPlan>;
      pause(comment?: string): Promise<RolloutPlan>;
      resume(comment?: string): Promise<RolloutPlan>;
      cancel(comment?: string): Promise<RolloutPlan>;
      /** Apply the next step now. */
      advance(comment?: string): Promise<RolloutPlan>;
      /** Run the guards now (bridge op flags.check_rollout_guards); a breach halts the plan unless dryRun. */
      checkGuards(opts?: { dryRun?: boolean }): Promise<{ plan: RolloutPlan; results: GuardResult[]; halted: "pause" | "rollback" | null }>;
    }
    interface FlagsApi {
      flag<K extends FlagKey>(key: K): FlagHandle<K>;
      /** Value read (server-side evaluation for a user). */
      get<K extends FlagKey>(key: K, user?: UserRef): Promise<FlagVal<K>>;
      /**
       * Per-user override by variant key (null clears). Read by every evaluation path, including SDK local eval
       * bootstrap. Served only while the flag has `allow_user_overrides` on in this environment (default off) and is
       * enabled (disabled wins over an override); otherwise it is stored but ignored, and the invocation log says so.
       */
      override<K extends FlagKey>(user: UserRef, key: K, variant: string | null, opts?: { ttlMs?: number }): Promise<void>;
      /** The environment's rollout plans (bridge op flags.list_rollout_plans), paged with limit/after. */
      rolloutPlans(opts?: { key?: FlagKey; status?: RolloutPlan["status"]; limit?: number; after?: string }): Promise<{ plans: RolloutPlan[]; next: string | null }>;
      /** The environment's scheduled flag changes by run_at (bridge op flags.list_scheduled_changes). */
      scheduledChanges(opts?: { key?: FlagKey; status?: ScheduledChange["status"]; limit?: number; after?: string }): Promise<{ scheduled_changes: ScheduledChange[]; next: string | null }>;
      /** One scheduled change by `fsc_` id. */
      scheduledChange(id: string): ScheduledChangeHandle;
    }

    // ───────── Journeys & messaging (05 §11) ─────────
    /** A custom journey node type (05 §11.1.1, R-28): shown in the builder palette; settings form from `input`, one branch per output port. */
    interface JourneyNodeDef {
      name: string;
      description?: string;
      /** Icon name from the dashboard icon set. */
      icon?: string;
      /** JSON Schema of the settings; each field is a literal or a Liquid binding over the template variable namespace (05 §11.5.2). */
      input?: JsonObject;
      /** Named output ports (1..20, default ["next"]); "error" receives failures when declared. */
      outputs?: ReadonlyArray<string>;
      /** JSON Schema of `data` (≤ 4 KB), readable downstream as nodes.<nodeId>.output. */
      output?: JsonObject;
      /** "sync": in the step job, deadline default 5 s / max 30 s, no retries. "durable" (default): own job, timeout 30 s / 15 min, retried with backoff. */
      execution?: "sync" | "durable";
      timeoutMs?: number;
      /** durable only, 1..20, default 3 */
      maxAttempts?: number;
    }
    interface JourneyNodeContext extends BaseContext {
      readonly user: HookUser;
      readonly journey: { readonly key: string; readonly version: number; readonly node: string; readonly enrollmentId: string };
      /** The node's settings with bindings resolved, validated against `input`. */
      readonly input: Readonly<JsonObject>;
      readonly vars: Readonly<JsonObject>;
      /** Outputs (and errors) of earlier custom nodes in this enrollment. */
      readonly nodes: Readonly<Record<string, { readonly output?: Readonly<JsonObject>; readonly error?: { readonly code: string; readonly message: string } }>>;
      /** True in journeys.test runs (sends go only to the member's own address). */
      readonly testMode: boolean;
      setVar(key: string, value: JsonValue): void;   // effect journeys.set_var
    }
    interface JourneyNodeResult { port: string; data?: JsonObject }
    interface JourneysApi {
      /** Hook id journeys.node:<slug>; always awaited by the enrollment, no `.background` variant. */
      node(slug: string, def: JourneyNodeDef): { get run(): HookPoint<JourneyNodeContext>; set run(h: HookSlot<JourneyNodeContext, JourneyNodeResult>) };
      enroll(journeyKey: string, user: UserRef, vars?: JsonObject): Promise<"enrolled" | "already_enrolled" | "ineligible">;
    }
    /** v1 channels (R-28); push and SMS join when they ship. */
    type MessageChannel = Open<"email" | "in_app" | "webhook" | "slack" | "discord">;
    interface MessageBeforeSendContext extends BaseContext {
      readonly user: HookUser;
      readonly channel: MessageChannel;
      readonly template: { readonly key: string; readonly version: number };
      readonly vars: Readonly<JsonObject>;
      cancel(reason: string): void;              // effect messaging.cancel
      setVar(key: string, value: JsonValue): void;   // effect messaging.set_var
    }
    /** An email provider implemented by a script (05 §11.4.1, R-28). */
    interface MessagingProviderDef {
      label: string;
      /** JSON Schema of the channel connection's config; `format: "ket-secret"` fields hold a project secret name and reach the script as a secrets.ref URL. */
      configSchema?: JsonObject;
    }
    interface ProviderConnection { readonly id: string; readonly name: string; readonly config: Readonly<JsonObject> }
    interface EmailAddress { readonly email: string; readonly name?: string }
    interface ProviderSendContext extends BaseContext {
      readonly user: HookUser;
      readonly connection: ProviderConnection;
      readonly message: {
        readonly deliveryId: string; readonly to: EmailAddress; readonly from: EmailAddress; readonly replyTo: EmailAddress | null;
        readonly subject: string; readonly html: string | null; readonly text: string | null;
        readonly headers: Readonly<Record<string, string>>;
        readonly category: "marketing" | "transactional" | "operational"; readonly topic: string | null; readonly tags: ReadonlyArray<string>;
      };
    }
    type ProviderSendResult =
      | { status: "sent"; providerMessageId?: string; costMicros?: number }
      | { status: "rejected"; reason: string; suppress?: "hard_bounce" | "invalid" }
      | { status: "retry"; retryAfterMs?: number; reason?: string };
    interface ProviderCallbackContext extends BaseContext {
      readonly connection: ProviderConnection;
      readonly request: { readonly method: string; readonly headers: Readonly<Record<string, string>>; readonly query: Readonly<Record<string, string>>; readonly body: string };
    }
    interface ProviderCallbackResult {
      events: ReadonlyArray<{ providerMessageId: string; status: "delivered" | "bounced" | "complained" | "opened" | "clicked" | "unsubscribed"; ts?: EpochMs; bounce?: "hard" | "soft" }>;
      response?: { status: number; body?: string };
    }
    interface MessagingProviderHooks {
      /** Hook id messaging.provider.send:<slug> (required). No `.background` variant. */
      get send(): HookPoint<ProviderSendContext>; set send(h: HookSlot<ProviderSendContext, ProviderSendResult>);
      /** Hook id messaging.provider.callback:<slug> (optional). No `.background` variant. */
      get callback(): HookPoint<ProviderCallbackContext>; set callback(h: HookSlot<ProviderCallbackContext, ProviderCallbackResult>);
    }
    interface MessagingApi {
      get beforeSend(): HookPoint<MessageBeforeSendContext>; set beforeSend(h: HookSlot<MessageBeforeSendContext>);
      /** Registers a script email provider `script:<slug>` (05 §11.4.1); assign `.send` (required) and `.callback`. */
      provider(slug: string, def: MessagingProviderDef): MessagingProviderHooks;
      /** Transactional send of one template to one user (bridge op messages.send, 05 §11.3.1). Needs the `messaging` capability.
       *  The template must be transactional or operational. idempotencyKey defaults to the invocation's key plus the call sequence. */
      send(req: { template: string; user: UserRef; channel?: MessageChannel; vars?: JsonObject; event?: { name: string; props?: JsonObject }; locale?: string; idempotencyKey?: string }):
        Promise<{ deliveryId: string; status: "queued" | "suppressed" | "deferred"; reason?: string; replayed: boolean }>;
    }

    // ───────── Schedules, jobs, computed, http, webhooks ─────────
    interface ScheduleContext extends BaseContext { readonly user: null; readonly schedule: { readonly name: string; readonly cron: string; readonly scheduledAt: EpochMs } }
    interface SchedulesApi { cron(name: string, expr: string, opts?: { timezone?: string }): { get run(): HookPoint<ScheduleContext>; set run(h: HookSlot<ScheduleContext>) } }
    interface JobContext<A extends JsonObject = JsonObject> extends BaseContext { readonly job: { readonly id: string; readonly name: string; readonly args: Readonly<A>; readonly enqueuedAt: EpochMs } }
    interface JobsApi {
      job<A extends JsonObject = JsonObject>(name: string): { get run(): HookPoint<JobContext<A>>; set run(h: HookSlot<JobContext<A>>) };
      enqueue(name: string, args?: JsonObject, opts?: { delayMs?: number; runAt?: EpochMs; uniqueKey?: string; maxAttempts?: number; user?: UserRef }): Promise<{ id: string }>;
    }
    type CompVal<K extends string> = K extends keyof ComputedMap ? ComputedMap[K] : JsonValue;
    interface ComputeContext<K extends string = string> extends BaseContext { readonly key: K; readonly params: Readonly<Record<string, string>> }
    interface ComputedApi {
      set<K extends string>(key: K, value: CompVal<K>, opts?: { user?: UserRef; ttlMs?: number; public?: boolean }): Promise<void>;
      get<K extends string>(key: K, opts?: { user?: UserRef }): Promise<CompVal<K> | undefined>;
      delete(key: string, opts?: { user?: UserRef }): Promise<void>;
      /** Read-through compute on /c/v1/compute/<key> miss; result cached ttlMs (default 60 s). */
      value<K extends string>(key: K, opts?: { ttlMs?: number }): { get compute(): HookPoint<ComputeContext<K>>; set compute(h: HookSlot<ComputeContext<K>, CompVal<K>>) };
    }
    type HttpMethod = "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
    interface HttpContext extends BaseContext {
      readonly request: Request; readonly params: Readonly<Record<string, string>>; readonly query: URLSearchParams;
      readonly auth: { readonly kind: "pk" | "sk"; readonly keyId: string };
    }
    interface HttpApi { route(spec: `${HttpMethod} /${string}`): { get handle(): HookPoint<HttpContext>; set handle(h: HookSlot<HttpContext, Response | JsonValue>) } }
    interface IncomingWebhookContext extends BaseContext {
      readonly webhook: { readonly id: string; readonly name: string; readonly receivedAt: EpochMs; readonly headers: Readonly<Record<string, string>>;
                          readonly body: string; json<T = JsonValue>(): T;
                          /** The scheme that verified the request (incoming_webhooks.create `scheme`). */
                          readonly verified: "standard_webhooks" | "stripe" | "github" | "gitlab" | "gitea" | "slack" | "shopify"
                                           | "twilio" | "jwt" | "basic" | "hmac" | "none" };
    }
    interface WebhooksApi { incoming(name: string): { get receive(): HookPoint<IncomingWebhookContext>; set receive(h: HookSlot<IncomingWebhookContext>) } }
    // ───────── UI Kit (19 §8) ─────────
    /** ctx of ui.props:<item path>: only the requesting user; `props` are the item's static props (its variant's). */
    interface UiPropsContext extends BaseContext {
      readonly item: { readonly id: string; readonly path: string; readonly kind: string; readonly version: string; readonly variant: string | null };
      /** The bound slot: consent_banner, feedback_widget, crash_dialog, in_app[:<message key>], survey[:<srv_id>]. */
      readonly slot: string;
      readonly props: Readonly<JsonObject>;
      readonly locale: string | null;
      /** The rest of the evaluation context (device, app, ctx, geo, request). */
      readonly context: Readonly<JsonObject>;
    }
    /** Merged over the static props, then checked against the item's props_schema; undefined keeps the static props. */
    type UiPropsResult = JsonObject;
    interface UiApi {
      /** A UI Kit item by repo path (`ui/in_app/promo`). */
      item(path: string): {
        /** Hook ui.props:<path> for items with "props": "script" (request path, 200 ms default, 1 s max, fail-open). */
        get props(): HookPoint<UiPropsContext>; set props(h: HookSlot<UiPropsContext, UiPropsResult | undefined>);
      };
    }

    // ───────── Railway (27 §16 idea 1, §18.2) ─────────
    /** ctx of railway.deployChanged: a tracked Railway service's deployment changed status (webhook or poll). */
    interface RailwayDeployContext extends BaseContext {
      readonly deployment: {
        readonly id: string; readonly serviceId: string; readonly service: string | null;
        /** BUILDING, DEPLOYING, SUCCESS, FAILED, CRASHED, REMOVED, SLEEPING … */
        readonly status: string; readonly previousStatus: string | null;
        readonly commitSha: string | null; readonly commitMessage: string | null; readonly author: string | null; readonly branch: string | null;
        readonly url: string | null; readonly at: EpochMs;
        /** webhook: Railway's notification rule; poll: the poller saw the change. */
        readonly source: "webhook" | "poll";
      };
      /** The railway install (`int_…`) that saw it. */
      readonly integrationId: string;
      /** The same event flat (#565): `previous` is the service's status before (any deployment). */
      readonly service: RailwayServiceView; readonly deploymentId: string; readonly status: string;
      readonly previous: string | null; readonly previousDeploymentId: string | null;
      readonly commit: string | null; readonly author: string | null; readonly message: string | null; readonly branch: string | null;
    }

    // ───────── Experiments (05 §8) ─────────
    /** Objects are the experiments.* Op outputs (snake_case). Reads need experiments: "read"; analyze/start/stop/conclude "write". */
    type ExperimentStatus = "draft" | "running" | "stopped" | "concluded" | "archived";
    interface Experiment {
      readonly id: string; readonly key: string; readonly name: string; readonly status: ExperimentStatus;
      readonly flag_key: string; readonly rule_id: string; readonly control_variant: string;
      readonly primary_metric_id: string; readonly started_at: string | null; readonly stopped_at: string | null;
      readonly analysis: Readonly<JsonObject>; readonly decision: Readonly<JsonObject> | null;
      /** Why it stopped: experiments.stop ("manual") or a breached guardrail with stop_on_guardrail. */
      readonly stop_reason: "manual" | "guardrail" | null;
      readonly [field: string]: unknown;
    }
    interface ExperimentVariantResult {
      readonly variant: string; readonly n: number; readonly mean: number; readonly stddev: number; readonly mean_cuped?: number;
      readonly effect?: number; readonly lift?: number; readonly uplift?: { readonly mean: number; readonly stddev: number };
      readonly ci?: readonly [number, number]; readonly p?: number; readonly cs?: readonly [number, number]; readonly p_sequential?: number;
      readonly p_adjusted?: number; readonly significant?: boolean; readonly outcome?: "win" | "loss" | "inconclusive";
      readonly chance_to_win?: number; readonly risk?: number; readonly risk_control?: number;
      readonly harm?: { readonly breached: boolean; readonly p: number | null; readonly bound: number; readonly effect: number };
      readonly error?: string | null;
    }
    interface ExperimentResult {
      readonly engine: "frequentist" | "bayesian"; readonly sequential: boolean; readonly alpha: number; readonly control: string;
      readonly srm: { readonly p: number; readonly ok: boolean; readonly units: Readonly<Record<string, number>> };
      readonly multi_exposed: number; readonly trustworthy: boolean;
      readonly guardrails: { readonly breached: ReadonlyArray<{ readonly metric: string; readonly key?: string; readonly variant: string }>; readonly untested?: ReadonlyArray<{ readonly metric: string; readonly key?: string; readonly variant: string; readonly error: string }> };
      readonly banners: ReadonlyArray<ExperimentBanner>;
      readonly metrics: ReadonlyArray<{
        readonly metric: string; readonly key?: string; readonly role: "primary" | "secondary" | "guardrail";
        readonly type: string; readonly direction: "increase" | "decrease"; readonly exploratory: boolean; readonly cuped: boolean;
        readonly variants: ReadonlyArray<ExperimentVariantResult>;
      }>;
    }
    interface ExperimentBanner {
      readonly level: "error" | "warning" | "info";
      readonly code: "srm_mismatch" | "guardrail_breached" | "stopped_on_guardrail" | "guardrail_untested" | "multi_exposed" | "low_sample" | "metric_error";
      readonly message: string; readonly metric?: string; readonly key?: string; readonly variant?: string;
    }
    interface ExperimentReadout {
      readonly experiment_id: string; readonly key: string; readonly status: ExperimentStatus; readonly computed_at: string | null;
      readonly verdict: "no_data" | "untrustworthy" | "guardrail_breached" | "ship" | "keep_control" | "inconclusive";
      readonly recommended_variant: string | null; readonly shipped_variant: string | null;
      /** Plain-text narrative built from the facts (never contradicts a significance flag). */
      readonly summary: string;
      readonly facts: ReadonlyArray<{
        readonly metric: string; readonly key: string | null; readonly role: "primary" | "secondary" | "guardrail"; readonly variant: string;
        readonly n: number; readonly effect: number | null; readonly relative: boolean; readonly interval: readonly [number, number] | null;
        readonly p: number | null; readonly chance_to_win: number | null; readonly significant: boolean;
        readonly outcome: "win" | "loss" | "inconclusive" | null; readonly harmed: boolean;
      }>;
      readonly banners: ReadonlyArray<ExperimentBanner>;
    }
    /** Per-variant sufficient statistics (x = CUPED covariate or ratio denominator). */
    interface SufficientStats {
      variant: string; n: number; sum_y?: number; sum_y2?: number; sum_x?: number; sum_x2?: number; sum_xy?: number; x_pos?: number;
      q_n?: number; q_nstar?: number; q?: number; q_lower?: number; q_upper?: number;
    }
    interface ExperimentComputeInput {
      control: string; variants: ReadonlyArray<{ variant: string; n: number }>; weights?: Record<string, number>; multi_exposed?: number;
      metrics: ReadonlyArray<{
        metric: string; role?: "primary" | "secondary" | "guardrail";
        type: "binomial" | "mean" | "ratio" | "quantile_unit" | "quantile_event"; direction?: "increase" | "decrease";
        cuped?: boolean; numerator?: "count" | "binomial"; denominator?: "count" | "binomial"; quantile?: number;
        variants: ReadonlyArray<SufficientStats>;
      }>;
      /** Same settings as an experiment's analysis (engine, alpha, sequential, n_star, cuped, prior_sd, correction, ...). */
      analysis?: JsonObject;
    }
    interface ExperimentPowerInput {
      metric?: string; days?: number; mean?: number; sd?: number; mde?: number; nPerArm?: number; alpha?: number; power?: number; arms?: number;
    }
    interface ExperimentPower {
      readonly alpha: number; readonly power: number; readonly arms: number; readonly mean: number; readonly sd: number;
      readonly baseline_units?: number; readonly mde?: number; readonly n_per_arm?: number; readonly n_total?: number;
      readonly n_given?: number; readonly mde_given?: number; readonly power_given?: number;
    }
    interface StoredExperimentResult { readonly experiment_id: string; readonly computed_at: string; readonly window_end: string; readonly result: ExperimentResult }
    interface ExperimentsApi {
      get(key: string): Promise<Experiment>;
      list(opts?: { status?: ExperimentStatus; limit?: number; after?: string }): Promise<{ readonly experiments: ReadonlyArray<Experiment>; readonly next: string | null }>;
      /** The latest stored analysis, null before the first. */
      results(key: string): Promise<StoredExperimentResult | null>;
      /** Analyze now (at most once a minute per experiment). */
      analyze(key: string): Promise<StoredExperimentResult>;
      /** Verdict, recommended variant, facts, banners and a narrative from the latest analysis. */
      readout(key: string): Promise<ExperimentReadout>;
      start(key: string): Promise<Experiment>;
      /** Re-freeze the (edited) rule and start the analysis window over. */
      restart(key: string): Promise<Experiment>;
      stop(key: string): Promise<Experiment>;
      conclude(key: string, variant: string, opts?: { applyFlag?: boolean; comment?: string }): Promise<Experiment>;
      /** The stats engine on statistics the script brings (no experiment, no ClickHouse). */
      compute(input: ExperimentComputeInput): Promise<ExperimentResult>;
      power(input: ExperimentPowerInput): Promise<ExperimentPower>;
      metrics(opts?: { limit?: number; after?: string }): Promise<{ readonly metrics: ReadonlyArray<Readonly<JsonObject>>; readonly next: string | null }>;
    }

    // ───────── Behavior, policies, insight transforms (02 §9.6, §10.9; 05 §8.6) ─────────
    /** behavior.vector needs users: "read". */
    interface BehaviorVector {
      readonly space: string; readonly modelVersion: number; readonly cluster: number;
      /** Top 32 dimensions by |z|, e.g. {"evt:purchase": 1.8}. */
      readonly dims: Readonly<Record<string, number>>;
    }
    interface BehaviorCluster {
      /** 1-based, as in BehaviorVector.cluster. */
      readonly cluster: number; readonly share: number; readonly vectors: number | null;
      readonly centroid: ReadonlyArray<number>;
      /** Input features with the largest |centroid value|, e.g. {"evt:purchase": 1.9}. */
      readonly top: Readonly<Record<string, number>>;
    }
    interface BehaviorApi {
      vector(user: UserRef, space: string): Promise<BehaviorVector | null>;
      /** The space's k-means clusters (Op behavior_spaces.clusters); needs policies: "read". k is 0 without clusters. */
      clusters(space: string, opts?: { version?: number }): Promise<{ readonly modelVersion: number | null; readonly k: number; readonly clusters: ReadonlyArray<BehaviorCluster> }>;
    }
    /** flag key → variant key */
    type PolicyAssignment = Readonly<Record<string, string>>;
    /** A user's row of the last assignment run (margin = gain over control, since = when the assignment began). */
    interface PolicyAssignmentRow {
      readonly assignment: PolicyAssignment; readonly margin: number; readonly sigma: number; readonly cluster: number;
      readonly since: string; readonly changed: boolean; readonly model_version: number; readonly at: string;
    }
    /** Op policies.explain (snake_case like the other Op outputs). */
    interface PolicyExplain {
      readonly policy_id: string; readonly key: string; readonly status: "draft" | "learning" | "active" | "paused" | "halted";
      readonly user_id: string;
      readonly assignment: PolicyAssignment | null;
      readonly reason: "policy" | "explore" | "holdout" | "learning" | "excluded" | "halted" | "paused" | "draft" | "not_served";
      /** The bucket arm of the user's appId (bucket_by user); null without one. */
      readonly arm: "holdout" | "explore" | "exploit" | null;
      /** Each candidate flag as served now. */
      readonly served: Readonly<Record<string, {
        readonly variant: string | null; readonly reason: string; readonly reason_detail: string | null;
        readonly rule_id: string | null; readonly policy_model: number | null;
      }>>;
      readonly vector: { readonly cluster: number; readonly model_version: number; readonly window_end: string } | null;
      /** Every scorer on the user's vector, best margin first; passes = margin > 0 and > minMarginZ · sigma. */
      readonly scores: ReadonlyArray<{
        readonly assignment: PolicyAssignment; readonly key: string; readonly margin: number; readonly sigma: number; readonly passes: boolean;
      }>;
      /** The model's pick now (null = control). */
      readonly choice: PolicyAssignment | null;
      /** model_version is the stored assignment's. */
      readonly model_version: number | null; readonly current_model: number | null; readonly assigned_model: number | null;
      /** true when the model was fitted with deltaSource "observational" (possibly biased). */
      readonly biased: boolean;
      /** "possibly biased (observational)" when biased, else null. */
      readonly badge: string | null;
      readonly row: PolicyAssignmentRow | null;
    }
    /** Op policies.assign: queued, or with wait the run's summary. */
    interface PolicyAssignRun {
      readonly id: string; readonly queued: boolean; readonly busy: boolean;
      readonly run: {
        readonly run_at: string; readonly mode: "full" | "incremental"; readonly model: number; readonly scored: number;
        readonly changed: number; readonly written: number; readonly watermark: number;
      } | null;
    }
    interface PolicyPatch {
      preset?: "conservative" | "balanced" | "aggressive";
      exploreBp?: number; holdoutBp?: number; deltaSource?: "randomized" | "observational"; minMarginZ?: number;
      targets?: ReadonlyArray<{ key: string; weight: number }>; caps?: Readonly<Record<string, number>>; status?: "active" | "paused";
    }
    interface PolicyTargetContext extends BaseContext {
      readonly user: null;
      readonly policy: { readonly key: string; readonly target: string; readonly dims: ReadonlyArray<string> };
    }
    type PolicyTargetResult = { dims: Record<string, number> } | { cohort: CohortKey };
    interface PolicyDecideContext extends BaseContext {
      readonly user: null;
      readonly policy: { readonly key: string; readonly modelVersion: number };
      readonly batch: ReadonlyArray<{
        readonly userId: string; readonly dims: Readonly<Record<string, number>>; readonly current: PolicyAssignment | null;
        readonly scores: ReadonlyArray<{ readonly assignment: PolicyAssignment; readonly margin: number }>;
      }>;
    }
    /** One fitted delta model (Op policies.model; policies.models omits deltas and diagnostics). */
    interface PolicyModel {
      readonly id: string; readonly version: number; readonly space_model_version: number;
      readonly delta_source: "randomized" | "observational";
      /** true when a delta came from observational data; badge is then "possibly biased (observational)". */
      readonly biased: boolean; readonly badge: string | null;
      readonly state: "ready" | "learning" | "blocked"; readonly current: boolean; readonly fitted_at: string;
      /** flag → variant → {n, n_control, source, days, exploitable, delta, raw, se, shrink, theta?, naive?, clusters?} */
      readonly deltas?: Readonly<JsonObject>;
      readonly diagnostics?: Readonly<JsonObject>;
    }
    /** Op policies.results / policies.check: the policy's experiment, arms holdout / explore / policy (05 §8.6.5). */
    interface PolicyResults {
      readonly policy_id: string; readonly key: string; readonly status: "draft" | "learning" | "active" | "paused" | "halted";
      readonly halt_reason: Readonly<JsonObject> | null;
      /** policies.check: this check halted the policy. */
      readonly halted: boolean;
      readonly experiment_id: string | null; readonly experiment_status: string | null; readonly started_at: string | null;
      /** The comparison arm: "holdout", or "explore" without a holdout. */
      readonly control: "holdout" | "explore" | null;
      readonly arms: ReadonlyArray<{ readonly arm: "holdout" | "explore" | "policy"; readonly share: number }>;
      readonly biased: boolean;
      /** "possibly biased (observational)" when biased. */
      readonly badge: string | null;
      readonly readout: Readonly<JsonObject> | null;
      /** {computed_at, window_end, result}; result.vs_explore compares the policy arm with the explore arm. */
      readonly result: Readonly<JsonObject> | null;
    }
    interface PolicyHandle {
      /** The policy (Op policies.get); needs policies: "read". */
      get(): Promise<Readonly<JsonObject>>;
      /** Fits the deltas (Op policies.fit): queued, or with wait the new model. Needs policies: "write". */
      fit(opts?: { wait?: boolean }): Promise<{ readonly id: string; readonly queued: boolean; readonly model: PolicyModel | null }>;
      /** A model with its deltas: version, else the serving one, else the latest (Op policies.model). */
      model(version?: number): Promise<PolicyModel>;
      models(opts?: { limit?: number; after?: string }): Promise<{ readonly models: ReadonlyArray<PolicyModel>; readonly next: string | null }>;
      /** The user's stored assignment (Op policies.assignment); null: none, the flags serve the rule's fallback. */
      assignment(user: UserRef): Promise<PolicyAssignment | null>;
      explain(user: UserRef): Promise<PolicyExplain>;
      /** The latest evaluation (Op policies.results); needs policies: "read". */
      results(): Promise<PolicyResults>;
      /** Analyzes now and halts on harm (Op policies.check, at most once a minute); needs policies: "write". */
      check(): Promise<PolicyResults>;
      /** Dry run on a sample of users (Op policies.preview): arm and variant shares, margins, caps. */
      preview(opts?: { sample?: number; minMarginZ?: number }): Promise<Readonly<JsonObject>>;
      /** Needs policies: "write"; same validation and audit as Op policies.update; status "active" starts or resumes, "paused" pauses. */
      update(patch: PolicyPatch): Promise<void>;
      /** Lifecycle (Ops policies.start/pause/resume/halt); need policies: "write". */
      start(): Promise<Readonly<JsonObject>>;
      pause(): Promise<Readonly<JsonObject>>;
      resume(): Promise<Readonly<JsonObject>>;
      halt(opts?: { note?: string }): Promise<Readonly<JsonObject>>;
      /** Assigns now (Op policies.assign): queued, or with wait run in the call. Needs policies: "write". */
      assign(opts?: { mode?: "full" | "incremental"; wait?: boolean }): Promise<PolicyAssignRun>;
      /** Hook policies.target:<key>: a target of kind "script", computed at each fit. */
      get target(): HookPoint<PolicyTargetContext>; set target(h: HookSlot<PolicyTargetContext, PolicyTargetResult | undefined>);
      /** Hook policies.decide:<key>: per assignment batch; return overrides by user id (null = fallback), others keep the model's choice. */
      get decide(): HookPoint<PolicyDecideContext>; set decide(h: HookSlot<PolicyDecideContext, Record<string, PolicyAssignment | null> | undefined>);
    }
    interface PoliciesApi {
      policy(key: string): PolicyHandle;
      list(opts?: { status?: "draft" | "learning" | "active" | "paused" | "halted"; limit?: number; after?: string }): Promise<{ readonly policies: ReadonlyArray<Readonly<JsonObject>>; readonly next: string | null }>;
    }
    /** Columnar: data[i] holds column i's values. */
    interface InsightTable { columns: ReadonlyArray<{ name: string; type: string }>; data: ReadonlyArray<ReadonlyArray<JsonValue>> }
    type InsightBlock =
      | { type: "chart"; table: string; viz: "line" | "bar" | "area" | "funnel" | "retention" | "pie" | "number"; x?: string; y: ReadonlyArray<string>; breakdown?: string; title?: string }
      | { type: "table"; table: string; columns?: ReadonlyArray<string>; title?: string }
      | { type: "stat"; table: string; column: string; label: string; unit?: "count" | "percent" | "usd_micros" | "ms" }
      | { type: "markdown"; text: string };
    /** A table, or named tables plus a layout of blocks (a view tile). */
    type InsightTransformResult = InsightTable | { tables: Readonly<Record<string, InsightTable>>; blocks: ReadonlyArray<InsightBlock> };
    interface InsightTransformContext extends BaseContext {
      readonly user: null;
      readonly result: InsightTable;
      readonly params: Readonly<Record<string, JsonValue>>;
      readonly meta: { readonly insight: string | null; readonly truncated: boolean };
    }
    type InsightExportFormat = "csv" | "xlsx" | "png" | "pdf";
    /** Overrides of the insight's or dashboard's own variables (15 §5.5). */
    interface InsightRunOptions {
      /** "1h" … "90d", or dateFrom/dateTo (ISO dates or times) */
      range?: string; dateFrom?: string; dateTo?: string;
      interval?: WindowUnit;
      filters?: ReadonlyArray<JsonObject>;
      /** SQL insight params by name */
      params?: JsonObject;
      /** IANA zone; default the project's */
      timezone?: string;
    }
    interface InsightExportOptions extends InsightRunOptions {
      format: InsightExportFormat;
      theme?: "light" | "dark"; scale?: 1 | 2 | 3;
      /** px of the chart at scale 1 (default 960 × 540) */
      width?: number; height?: number;
      /** BCP 47 tag for labels, numbers, day names and the week start (default the project's) */
      locale?: string;
      /** pdf/xlsx: the data table (default true) and the chart image (default true) */
      table?: boolean; chart?: boolean;
    }
    interface InsightsApi {
      /** Hook insights.transform:<name>, sync only, sandbox pool, no capabilities (02 §10.9). */
      transform(name: string): { get run(): HookPoint<InsightTransformContext>; set run(h: HookSlot<InsightTransformContext, InsightTransformResult>) };
      /** Runs a saved insight in this env as the script (capability insights: "read"; SQL insights too; PII-tagged values masked unless pii). */
      run(id: string, opts?: InsightRunOptions): Promise<InsightTable & { readonly meta: JsonObject }>;
      /** A saved insight or a dashboard as a file (R-33, 15 §6), ≤ 8 MiB; pass it as Discord files or Slack attachments. */
      export(target: { insight: string } | { dashboard: string } | { report: string }, opts: InsightExportOptions): Promise<KetFile>;
    }

    // ───────── Connectors (utils.app.db) ─────────
    interface QueryOptions { timeoutMs?: number; maxRows?: number; cacheTtlMs?: number }
    interface SqlResult<R> {
      readonly rows: R[]; readonly rowCount: number; readonly columns: string[]; readonly truncated: boolean;
      /** First keyword of the statement, lowercased ("select", "insert", ...). */
      readonly command: string;
      /** mysql / sqlite: the last AUTO_INCREMENT / rowid of a write, else null. */
      readonly lastInsertId?: number | null;
    }
    interface SqlClient { query<R extends JsonObject = JsonObject>(sql: string, params?: ReadonlyArray<JsonValue>, opts?: QueryOptions): Promise<SqlResult<R>> }
    interface RedisClient {
      get(key: string): Promise<string | null>; mget(keys: ReadonlyArray<string>): Promise<(string | null)[]>;
      hget(key: string, field: string): Promise<string | null>; hgetall(key: string): Promise<Record<string, string>>;
      exists(...keys: string[]): Promise<number>; ttl(key: string): Promise<number>;
      smembers(key: string): Promise<string[]>; sismember(key: string, member: string): Promise<boolean>;
      zscore(key: string, member: string): Promise<number | null>; zrange(key: string, start: number, stop: number): Promise<string[]>;
      /** write mode only */
      set(key: string, value: string, opts?: { pxMs?: number; nx?: boolean }): Promise<"OK" | null>;
      del(...keys: string[]): Promise<number>; incrby(key: string, by: number): Promise<number>;
      hset(key: string, fields: Record<string, string>): Promise<number>; expire(key: string, seconds: number): Promise<boolean>;
      /** Raw command, checked against the connector's read/write command allowlist. */
      command(args: ReadonlyArray<string | number>): Promise<JsonValue>;
    }
    /** Sort keys in order: an object keeps key order only for one key; use pairs for several. */
    type MongoSort = JsonObject | ReadonlyArray<readonly [string, 1 | -1]>;
    /** Filters and documents are extended JSON: {"$oid": hex}, {"$date": iso | ms}, {"$numberDecimal": s}, {"$numberLong": s},
     *  {"$base64": b}. Results come back as plain JSON: ObjectIds as hex strings, dates ISO 8601. */
    interface MongoCollection<T extends JsonObject> {
      findOne(filter: JsonObject, opts?: { projection?: JsonObject; sort?: MongoSort; skip?: number }): Promise<T | null>;
      /** At most maxRows documents (default 1000). */
      find(filter: JsonObject, opts?: { limit?: number; skip?: number; sort?: MongoSort; projection?: JsonObject; hint?: string | JsonObject }): Promise<T[]>;
      countDocuments(filter: JsonObject, opts?: { limit?: number; skip?: number }): Promise<number>;
      estimatedDocumentCount(): Promise<number>;
      distinct(field: string, filter?: JsonObject): Promise<JsonValue[]>;
      /** $out / $merge need write mode; other pipelines get a closing $limit of maxRows. */
      aggregate(pipeline: ReadonlyArray<JsonObject>, opts?: { maxRows?: number }): Promise<JsonObject[]>;
      /** write mode only from here on */
      insertOne(doc: T): Promise<{ insertedId: string }>;
      insertMany(docs: ReadonlyArray<T>): Promise<{ insertedIds: string[]; insertedCount: number }>;   // ≤ 1000
      updateOne(filter: JsonObject, update: JsonObject | ReadonlyArray<JsonObject>, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      updateMany(filter: JsonObject, update: JsonObject | ReadonlyArray<JsonObject>, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      replaceOne(filter: JsonObject, doc: T, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      deleteOne(filter: JsonObject): Promise<{ deleted: number }>;
      deleteMany(filter: JsonObject): Promise<{ deleted: number }>;
    }
    interface MongoClient { collection<T extends JsonObject = JsonObject>(name: string): MongoCollection<T> }
    interface HttpResult {
      readonly status: number; readonly headers: Readonly<Record<string, string>>;
      /** The text, or {$base64} when not UTF-8; cut at 4 MiB (truncated). */
      readonly body: string | { readonly $base64: string }; readonly truncated: boolean;
      json<T = JsonValue>(): T; text(): string;
    }
    /** Paths are relative to the connector's base URL (no "..", "//", "?" or "#"); read mode sends GET and HEAD only. */
    interface HttpRequestOptions {
      query?: Record<string, string | number | boolean | ReadonlyArray<string | number | boolean>>;
      headers?: Record<string, string>; timeoutMs?: number;
    }
    interface HttpConnectorClient {
      request(method: HttpMethod, path: string, opts?: HttpRequestOptions & { json?: JsonValue; body?: string; body_base64?: string }): Promise<HttpResult>;
      get(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      head(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      delete(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      post(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
      put(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
      patch(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
    }
    /** prometheus, loki and tempo connectors (12 §7.2). Times are unix seconds (values above 1e11 are read as ms) or ISO 8601. */
    type ObsTime = number | string;
    /** A metric series: [unix seconds, value] points; NaN and infinities are null. */
    interface PromSeries { readonly labels: Readonly<Record<string, string>>; readonly points: ReadonlyArray<readonly [number, number | null]> }
    /** At most 500 series and 200 000 points per call (truncated). */
    interface PromResult {
      readonly result_type: "matrix" | "vector" | "scalar" | "string"; readonly series: ReadonlyArray<PromSeries>;
      readonly truncated: boolean; readonly warnings: ReadonlyArray<string>;
    }
    interface PrometheusClient {
      /** Instant query (`GET api/v1/query`). */
      query(expr: string, opts?: { time?: ObsTime }): Promise<PromResult>;
      /** Range query; end defaults to now, start to an hour before, step (seconds or "1m") to range / 250; ≤ 11 000 steps. */
      queryRange(expr: string, opts?: { start?: ObsTime; end?: ObsTime; step?: number | string }): Promise<PromResult & { readonly start: number; readonly end: number; readonly step: number }>;
      series(match: string | ReadonlyArray<string>, opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly series: ReadonlyArray<Readonly<Record<string, string>>>; readonly truncated: boolean }>;
      labels(opts?: { match?: string | ReadonlyArray<string>; start?: ObsTime; end?: ObsTime }): Promise<{ readonly labels: ReadonlyArray<string>; readonly truncated: boolean }>;
      labelValues(label: string, opts?: { match?: string | ReadonlyArray<string>; start?: ObsTime; end?: ObsTime }): Promise<{ readonly values: ReadonlyArray<string>; readonly truncated: boolean }>;
    }
    /** Log lines as [unix seconds, line], at most 5000 in all per call. */
    interface LokiLogs {
      readonly result_type: "streams"; readonly truncated: boolean;
      readonly streams: ReadonlyArray<{ readonly labels: Readonly<Record<string, string>>; readonly entries: ReadonlyArray<readonly [number, string]> }>;
    }
    /** limit 1..5000 lines (default 100), direction backward (default) or forward. */
    interface LokiOptions { limit?: number; direction?: "backward" | "forward" }
    interface LokiClient {
      /** Log queries answer streams, metric queries (rate, count_over_time) series. */
      query(expr: string, opts?: LokiOptions & { time?: ObsTime }): Promise<LokiLogs | PromResult>;
      queryRange(expr: string, opts?: LokiOptions & { start?: ObsTime; end?: ObsTime; step?: number | string }): Promise<LokiLogs | PromResult>;
      logs(expr: string, opts?: LokiOptions & { start?: ObsTime; end?: ObsTime }): Promise<LokiLogs>;
      labels(opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly labels: ReadonlyArray<string>; readonly truncated: boolean }>;
      labelValues(label: string, opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly values: ReadonlyArray<string>; readonly truncated: boolean }>;
    }
    interface TempoSpan {
      readonly span_id: string; readonly parent_span_id: string | null; readonly name: string; readonly kind: string;
      readonly status: "unset" | "ok" | "error"; readonly status_message: string | null; readonly service: string;
      readonly scope: string | null; readonly ts: string; readonly offset_ns: number; readonly duration_ns: number;
      readonly attributes: Readonly<Record<string, JsonValue>>; readonly resource: Readonly<Record<string, JsonValue>>;
    }
    /** The shape of Ket's own trace view; at most 5000 spans (truncated). */
    interface TempoTrace {
      readonly trace_id: string; readonly start: string; readonly duration_ms: number; readonly span_count: number;
      readonly error_count: number; readonly services: ReadonlyArray<string>; readonly spans: ReadonlyArray<TempoSpan>;
      readonly truncated: boolean;
    }
    interface TempoClient {
      /** not_found for an unknown id. */
      trace(id: string): Promise<TempoTrace>;
      /** TraceQL search; limit 1..100 traces (default 20). */
      search(traceql: string, opts?: { start?: ObsTime; end?: ObsTime; limit?: number; spss?: number }): Promise<{ readonly traces: ReadonlyArray<{ readonly trace_id: string; readonly root_service: string | null; readonly root_name: string | null; readonly start: number | null; readonly duration_ms: number | null }> }>;
      tags(opts?: { scope?: "resource" | "span" | "intrinsic" | "event" | "link" }): Promise<{ readonly scopes: ReadonlyArray<{ readonly name: string; readonly tags: ReadonlyArray<string> }> }>;
      tagValues(tag: string, opts?: { q?: string }): Promise<{ readonly values: ReadonlyArray<{ readonly type: string; readonly value: string }>; readonly truncated: boolean }>;
    }
    type ConnectorClient<K> =
      K extends "postgres" | "mysql" | "sqlite" | "clickhouse" ? SqlClient :
      K extends "redis" ? RedisClient : K extends "mongodb" ? MongoClient : K extends "http" ? HttpConnectorClient :
      K extends "prometheus" ? PrometheusClient : K extends "loki" ? LokiClient : K extends "tempo" ? TempoClient :
      SqlClient & RedisClient & MongoClient & HttpConnectorClient & PrometheusClient & LokiClient & TempoClient;   // untyped project: everything, checked at runtime

    // ───────── Secrets & files ─────────
    /** Placeholder string "https://ket-secret.invalid/<name>": a syntactically valid URL (`.invalid` is reserved, RFC 6761), so
     *  `new URL(ref)` and `ref + "/path"` work inside the isolate. Ket substitutes it in outbound URL and header values only
     *  (§5.5); the plaintext never enters JS, so it cannot reach a log line, error or ctx capture. Values are per env. */
    type SecretRef = string & { readonly __ketSecretRef: unique symbol };
    interface SecretsApi {
      ref(name: SecretName): SecretRef;
      /** Plaintext, for SDKs that need the raw value. Any project secret; the bridge scrubs the value from this invocation's logs (§11). */
      get(name: SecretName): Promise<string>;
    }
    interface KetFile { readonly name: string; readonly contentType: string; readonly data: Uint8Array }

    // ───────── Webhook helper payloads ─────────
    interface DiscordMessage {
      content?: string;                 // ≤ 2000 chars (throws "invalid_input" above)
      username?: string; avatarUrl?: string;
      embeds?: ReadonlyArray<JsonObject>;   // ≤ 10
      files?: ReadonlyArray<KetFile>;
      allowedMentions?: { parse?: ReadonlyArray<"everyone" | "users" | "roles">; users?: string[]; roles?: string[] };
      threadId?: string;
    }
    interface SlackMessage {
      text?: string; blocks?: ReadonlyArray<JsonObject>; threadTs?: string;
      /** Uploaded as Slack files (files.getUploadURLExternal + files.completeUploadExternal), shared to `channel`. Incoming-webhook URLs can't carry files, so attachments need `botToken` (files:write) and `channel`. */
      attachments?: ReadonlyArray<KetFile>;
      botToken?: SecretRef; channel?: string;
    }
    interface WebhookResult { readonly ok: boolean; readonly status: number; readonly body: string }
    /** utils.notify (12 §2.5): severity defaults to "info"; dedupKey groups repeats where the channel supports it. */
    interface NotifyMessage { title: string; text: string; severity?: "critical" | "error" | "warning" | "info"; url?: string; dedupKey?: string }

    // ───────── smartDecide ─────────
    interface DecideBase { input?: string | ReadonlyArray<AiMessage> /* default: current AI request's last user message */; instructions?: string; timeoutMs?: number; cacheTtlMs?: number }

    // ───────── utils.trace (13 §23) ─────────
    type TraceAttrs = Record<string, string | number | boolean>;
    interface TraceUtils {
      /** Times `fn` as a child span of the current hook invocation; attributes ≤ 16, values ≤ 1 KiB. */
      span<T>(name: string, fn: () => T | Promise<T>, attrs?: TraceAttrs): Promise<T>;
      /** Adds an event (a log point) to the current span. */
      event(name: string, attrs?: TraceAttrs): void;
      /** The request id (`req_…`) when the hook runs on a request, else null. */
      readonly requestId: string | null;
    }

    // ───────── utils ─────────
    interface Utils {
      now(): EpochMs;                    // coarse: advances on I/O
      /** Start of today in the project timezone. */
      today(): EpochMs;
      days(n: number): number; hours(n: number): number; minutes(n: number): number; seconds(n: number): number;
      /** Parse epoch-s, epoch-ms or ISO-8601 into epoch ms; null when unparseable (for app-sent dates like props.creation_date). */
      time(v: unknown): EpochMs | null;
      int(v: unknown, fallback?: number): number;          // parseInt-like, NaN → fallback (default 0)
      float(v: unknown, fallback?: number): number;
      bool(v: unknown): boolean;
      clamp(n: number, min: number, max: number): number;
      hash(input: string, algo?: "sha256" | "murmur3"): string;
      /** Same bucketing as flags: 0..9999 */
      bucket(key: string, salt?: string): number;
      uuid(): string;
      app: { db<N extends Open<Extract<keyof ConnectorMap, string>>>(name: N): ConnectorClient<N extends keyof ConnectorMap ? ConnectorMap[N] : unknown> };
      /** fetch with secret refs, timeout and JSON helpers. Sent as {url_ref, …} straight to bridge op net.fetch (no global fetch);
       *  global fetch() also works for plain URLs via the Egress entrypoint. */
      fetch(url: string | SecretRef, init?: Omit<RequestInit, "headers" | "cache"> & { headers?: Record<string, string | SecretRef>; timeoutMs?: number; /** Response cache (R-35, 16 §15; planned, #319): off unless set; "http" follows the response's cache headers (RFC 9111). The response carries ket-cache: hit | stale | revalidated | miss | bypass */ cache?: "http" | FetchCacheOptions; json?: JsonValue; /** response body cap in bytes (≤ 8 MiB); a larger body fails with quota_exceeded */ maxBytes?: number; /** Standard Webhooks signature headers from a named secret, computed server side */ sign?: { secret: string; id?: string } }): Promise<Response>;
      /** Built on utils.fetch; multipart when files are present. */
      discordWebhook(url: string | SecretRef, msg: DiscordMessage): Promise<WebhookResult>;
      slackWebhook(url: string | SecretRef, msg: SlackMessage): Promise<WebhookResult>;
      /** sign: Standard Webhooks (webhook-id / webhook-timestamp / webhook-signature "v1,<base64 HMAC-SHA256>"), same as every Ket-originated webhook (08 §3.3). */
      webhook(url: string | SecretRef, body: JsonValue, opts?: { method?: "POST" | "PUT"; headers?: Record<string, string | SecretRef>;
              sign?: { secret: SecretName } }): Promise<WebhookResult>;
      /** Sends through a notification_channel integration of the env (Discord, Slack, ntfy, Telegram, …). Background and durable hooks only:
       *  a sync request-path hook gets forbidden_capability (reason notify). Needs capabilities({ notify: ["<name>"] }). */
      notify(integration: string, msg: NotifyMessage): Promise<{ ok: true } | { ok: false; error: string }>;
      file(name: string, content: string | ArrayBuffer | Uint8Array, contentType?: string): KetFile;
      /** scheme "standard-webhooks" checks webhook-id/timestamp/signature headers (5 min tolerance); "raw" checks one HMAC over payload. */
      verifyHmac(opts: { secret: SecretName; payload: string; scheme?: "standard-webhooks" | "raw"; headers?: Record<string, string>;
                         signature?: string; algo?: "sha256" | "sha1"; encoding?: "hex" | "base64" }): Promise<boolean>;
      /** Resolves undefined on timeout or failure (= keep the requested model / no decision). Never throws for deadline. */
      smartDecide(req: DecideBase & { mode: "pickModel"; models: DecidingSet | ReadonlyArray<ModelRef> }): Promise<ModelRef | undefined>;
      smartDecide<T extends string>(req: DecideBase & { mode: "classify"; labels: ReadonlyArray<T> | Readonly<Record<T, string>> }): Promise<T | undefined>;
      smartDecide(req: DecideBase & { mode: "boolean"; question: string }): Promise<boolean | undefined>;
      /** Functions exposed by Elixir hook modules via ext_functions/0 (§13). */
      ext: { readonly [name: string]: (args: JsonObject) => Promise<JsonValue> };
      /** Scratch runs only (§22); elsewhere every call throws forbidden_capability. */
      scratchpad: ScratchpadUtils;
      /** The script's own spans in its invocation's request trace (13 §23); no capability; no-ops outside a recorded request. */
      trace: TraceUtils;
      /** Ad spend rows of spend sources (22 §9.4); needs capabilities({ adSpend: "read" | "write" }). */
      adSpend: AdSpendUtils;
      /** Chart annotations of the script's project (22 §20); needs capabilities({ annotations: "read" | "write" }). */
      annotations: AnnotationsUtils;
      /** Legal documents of the script's project (22 §18); needs capabilities({ legal: "read" | "write" }). */
      legal: LegalUtils;
      /** KRM series, PromQL and monitors of the env (26 §15.2); needs capabilities({ metrics: "read" }). */
      metrics: MetricsApi;
      /** Ket on Railway (27 §18.1); needs capabilities({ railway: "read" }), scale.apply needs railway: "admin". */
      railway: RailwayApi;
      /** Another Ket instance by the name of its integration (21 §10); needs capabilities({ ketPeers: { "<name>": "read" | "write" } }).
       *  `env`: the environment its calls name when they give none. */
      ket: { connect<N extends Open<Extract<keyof PeerMap, string>>>(name: N, opts?: { env?: string }): KetPeerClient<N extends keyof PeerMap ? PeerMap[N] : unknown> };
      /** Traces, logs and metrics of the env and its federated sources (21 §10); needs capabilities({ obs: "read" }). */
      obs: ObsUtils;
      /** Cloudflare (28 §18.1); needs capabilities({ cloudflare: "read" }), setWorkerExport needs cloudflare: "admin". */
      cloudflare: CloudflareApi;
      /** Surveys linked to form platforms (14 §10.4); no capability. */
      surveys: SurveysUtils;
      /** Cap, the proof-of-work CAPTCHA (12 §8); no capability. */
      cap: CapUtils;
    }

    interface CapUtils {
      /** Checks a visitor's Cap token with the Cap server of a `cap` integration (cap.verify). Single use: a second check
       *  of the same token fails. success is true only when Cap accepted it; unavailable: the Cap server did not answer,
       *  so the token was not judged. Allowed in every hook class, within the hook's deadline. */
      verify(integration: string, token: string): Promise<CapResult>;
    }
    interface CapResult {
      success: boolean;
      /** Why not: "Token expired", "Token not found" (used before or made up) … */
      error: string | null;
      unavailable: boolean;
      /** The action the widget was solved for, when it names one. */
      action: string | null;
      riskFlags: ReadonlyArray<string>;
      behavior: JsonObject | null;
    }

    interface SurveysUtils {
      /** A user's own link to a linked survey's platform form (surveys.link): the respondent hidden field carries a
       *  signed token, so the response comes back linked to that user and fires feedback.surveyResponse. Give userId
       *  (the appId) or anonymousId; params are more URL parameters. */
      link(survey: string, opts: { userId?: string; anonymousId?: string; params?: Record<string, string> }): Promise<string>;
    }

    // ───────── Railway (27 §18.1); metrics are read through utils.metrics with the railway.* names ─────────
    type RailwayReplicaStatus = "INITIALIZING" | "RUNNING" | "RESTARTING" | "CRASHED" | "EXITED" | "UNRESPONSIVE" | "STOPPED" | "REMOVING" | "REMOVED";
    interface RailwayReplica {
      id: string; service: string; region: string; deploymentId: string; status: RailwayReplicaStatus;
      node: string | null; clustered: boolean | null; monitor: string;
    }
    interface RailwayLayout { readonly [region: string]: number }
    interface RailwayScaleChange { id: string; state: "pending" | "applying" | "waiting" | "done" | "failed" | "rolled_back"; before: RailwayLayout; after: RailwayLayout; error: string | null }
    interface RailwayEdgeLog {
      requestId: string; ts: EpochMs; method: string; path: string; status: number; totalMs: number; upstreamMs: number;
      edgeRegion: string; replicaId: string; upstreamErrors: string | null; edgeOnly: boolean;
    }
    interface RailwayApi {
      status(): Promise<{ detected: boolean; connected: boolean; project: string | null; environment: string | null; service: string | null; region: string | null; strategy: string }>;
      replicas(q?: { service?: string }): Promise<ReadonlyArray<RailwayReplica>>;
      edgeLog(requestId: string): Promise<RailwayEdgeLog | null>;
      scale: {
        get(q?: { service?: string }): Promise<{ layout: RailwayLayout; max: number | null }>;
        preview(layout: RailwayLayout, q?: { service?: string }): Promise<{ ok: boolean; refusals: ReadonlyArray<string>; warnings: ReadonlyArray<string> }>;
        apply(layout: RailwayLayout, q?: { service?: string; reason?: string }): Promise<RailwayScaleChange>;
      };
    }

    // ───────── Cloudflare (28 §18.1); metrics are read through utils.metrics with the cloudflare.* names ─────────
    interface CloudflareDestination {
      id: string; name: string; signals: ReadonlyArray<"traces" | "logs">; envId: string;
      cloudflareName: string | null; mode: "paste" | "api" | "tail"; lastDeliveryAt: EpochMs | null; itemsLastHour: number;
    }
    interface CloudflareWorker {
      name: string; accountId: string; traces: boolean; logs: boolean;     // exports of this worker to a destination of this env
      destinations: ReadonlyArray<string>; headSamplingRate: number | null; tracked: boolean; lastDeployAt: EpochMs | null;
    }
    interface CloudflareEdgeLog {
      rayId: string; ts: EpochMs; method: string; host: string; path: string; status: number; originStatus: number | null;
      colo: string; cacheStatus: string | null; securityAction: string | null; workerScript: string | null; totalMs: number | null;
    }
    interface CloudflareLogpushJob { id: string; dataset: string; enabled: boolean; lastComplete: EpochMs | null; lastError: string | null }
    interface CloudflareApi {
      destinations(): Promise<ReadonlyArray<CloudflareDestination>>;
      /** The workers of the env's Cloudflare connections, read from Cloudflare now. */
      workers(): Promise<ReadonlyArray<CloudflareWorker>>;
      /** The HTTP row of a ray id (with or without -SJC) or a `req_…` id; null when no Logpush row arrived. */
      edgeLog(rayOrRequestId: string): Promise<CloudflareEdgeLog | null>;
      logpushJobs(): Promise<ReadonlyArray<CloudflareLogpushJob>>;
      /** Turns the export of a worker to this env's destinations on or off at Cloudflare. The next `wrangler deploy` undoes it
       *  unless `wranglerDiff` goes into the worker's wrangler.toml. */
      setWorkerExport(worker: string, q: { traces?: boolean; logs?: boolean }): Promise<{ ok: boolean; wranglerDiff: string }>;
    }

    // ───────── metrics (26 §15.2) ─────────
    interface MetricPoint { ts: EpochMs; value: number; min?: number; max?: number; p95?: number }
    interface MetricSeries { metric: string; monitor: string; labels: Readonly<Record<string, string>>; points: ReadonlyArray<MetricPoint> }
    interface MetricsQuery {
      metric: string; monitors?: ReadonlyArray<string>; labels?: Readonly<Record<string, string>>;
      aggregation?: "avg" | "min" | "max" | "p95" | "last" | "sum" | "rate" | "increase";
      groupBy?: ReadonlyArray<string>; since: EpochMs; until?: EpochMs; stepMs?: number;
    }
    interface Monitor {
      id: string; name: string; state: "pending" | "online" | "degraded" | "offline" | "disabled";
      lastSeenAt: EpochMs | null; version: string | null; os: string | null; arch: string | null; labels: Readonly<Record<string, string>>;
    }
    interface MetricsApi {
      /** krm_metrics.query: monitors by name, id or glob; null buckets (gaps) are left out of points. */
      query(q: MetricsQuery): Promise<ReadonlyArray<MetricSeries>>;
      /** krm_metrics.latest: the newest point of each series within the last 5 minutes. */
      latest(q: Omit<MetricsQuery, "since" | "until" | "stepMs">): Promise<ReadonlyArray<{ metric: string; monitor: string; labels: Readonly<Record<string, string>>; ts: EpochMs; value: number }>>;
      /** obs.promql (21 §5.3.4) in the script's env: an instant query at `at`, a range query with since/until/stepMs. */
      promql(query: string, opts?: { at?: EpochMs; since?: EpochMs; until?: EpochMs; stepMs?: number }): Promise<JsonValue>;
      monitors: { list(q?: { state?: Monitor["state"]; label?: string }): Promise<ReadonlyArray<Monitor>>; get(name: string): Promise<Monitor | null> };
    }

    // ───────── Ket peers (21 §10) ─────────
    /** The connected Ket instances and the Ops each one shares, generated by `ket types` from the last handshake. */
    type PeerMap = RegOf<"ketPeers", Record<string, unknown>>;
    type PeerOps<P> = P extends { ops: infer M } ? M : Record<never, never>;
    type PeerOpInput<P, O> = O extends keyof PeerOps<P> ? (PeerOps<P>[O] extends { input: infer I } ? I : JsonObject) : JsonObject;
    /** An Op the generated types do not have answers `any`; the share checks it at run time. */
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    type PeerOpOutput<P, O> = O extends keyof PeerOps<P> ? (PeerOps<P>[O] extends { output: infer R } ? R : any) : any;
    interface PeerCallOptions {
      /** At most this long; never longer than the hook has left. A timeout throws deadline_exceeded. */
      timeoutMs?: number;
      /** The environment of the other instance: id, slug or "project/env". Default: the only shared one, else the one with this env's slug. */
      env?: string;
    }
    interface PeerInfo {
      readonly instanceId: string; readonly name: string | null; readonly ketVersion: string; readonly apiVersion: string;
      readonly dataKinds: ReadonlyArray<string>; readonly mode: "read" | "read_write"; readonly sql: boolean; readonly expiresAt: EpochMs | null;
      readonly environments: ReadonlyArray<{ readonly id: string; readonly slug: string; readonly name: string; readonly kind: string; readonly project: string }>;
    }
    /** A user of the other instance: a snapshot, without the handles of a local User. */
    interface PeerUser {
      readonly id: string; readonly appId: string | null; readonly createdAt: EpochMs | null; readonly lastSeenAt: EpochMs | null;
      readonly props: Readonly<Record<string, JsonValue>>;
    }
    /**
     * Another Ket instance (a `ket` integration). Each method runs one Op there, as far as its share allows: else it throws
     * forbidden_capability with details.peer_scope. Users are named by appId, or by the usr_ id they have on that instance.
     */
    interface KetPeerClient<P = unknown> {
      readonly name: string;
      /** The other instance and what it shares, as of the last handshake (no call). */
      info(): Promise<PeerInfo>;
      /** Any Op of the share, by the types `ket types` generated. The env_id, project_id and org_id of an input are filled in. wait: a long run's end. */
      op<O extends Open<Extract<keyof PeerOps<P>, string>>>(name: O,
        ...args: {} extends PeerOpInput<P, O>
          ? [input?: PeerOpInput<P, O>, opts?: PeerCallOptions & { wait?: boolean }]
          : [input: PeerOpInput<P, O>, opts?: PeerCallOptions & { wait?: boolean }]): Promise<PeerOpOutput<P, O>>;
      /** One read-only SELECT over the shared data. `params` are the values of its {name:Type} parameters; dialect "raw" is the SQL of the other
       *  instance's analytics backend. Needs a share with sql on and pii raw. */
      sql<R extends JsonObject = JsonObject>(query: string, params?: JsonObject, opts?: PeerCallOptions & { dialect?: "ketql" | "raw" }): Promise<SqlResult<R>>;
      /** events.capture there; without a user the event is anonymous. A ctx passes its user. Needs ketPeers "write". */
      readonly events: { trigger(name: string, from?: BaseContext | { user?: UserRef | null; props?: JsonObject; ts?: EpochMs }): Promise<{ id: string }> };
      readonly users: { get(ref: UserRef): Promise<PeerUser | null> };
      readonly insights: Pick<InsightsApi, "run">;
      readonly flags: {
        /** The flag's value there, for a user by appId. */
        get(key: string, user?: UserRef): Promise<FlagValue | undefined>;
        /** Needs ketPeers "write". */
        override(user: UserRef, key: string, variant: string | null, opts?: { ttlMs?: number }): Promise<void>;
      };
      /** set and delete need ketPeers "write". */
      readonly computed: {
        get(key: string, opts?: { user?: UserRef }): Promise<JsonValue | undefined>;
        set(key: string, value: JsonValue, opts?: { user?: UserRef; ttlMs?: number; public?: boolean }): Promise<void>;
        delete(key: string, opts?: { user?: UserRef }): Promise<void>;
      };
    }

    // ───────── Observability queries (21 §4.4, §5.3) ─────────
    interface ObsSourceStatus {
      readonly name: string; readonly type: "local" | "peer" | "integration"; readonly kind: string;
      readonly status: "ok" | "error" | "timeout"; readonly error: string | null; readonly partial: boolean; readonly took_ms: number; readonly items: number;
    }
    interface ObsUtils {
      /** One query over Ket's own telemetry, Ket peers and every federated source at once (obs.query). A source that fails or is slower than
       *  timeoutMs (default 10 s, at most what the hook has left) is listed in `sources` and the others still answer. */
      query(q: { shape: "trace_get" | "trace_search" | "log_search" | "metric_range" | "labels"; query: JsonObject; sources?: "all" | ReadonlyArray<string>; timeoutMs?: number }):
        Promise<{ readonly shape: string; readonly result: JsonObject; readonly sources: ReadonlyArray<ObsSourceStatus>; readonly partial: boolean; readonly cached: boolean }>;
      /** The sources of this env by name, with their signals and health (obs.sources). */
      sources(): Promise<ReadonlyArray<{ readonly name: string; readonly type: "local" | "peer" | "integration"; readonly kind: string; readonly signals: ReadonlyArray<"traces" | "logs" | "metrics">; readonly status: string; readonly error: string | null }>>;
      /** PromQL over the env's metrics: an instant query at `end` (default now), a range query with `start`. */
      promql(query: string, opts?: { start?: EpochMs; end?: EpochMs; stepMs?: number }): Promise<JsonObject>;
      /** LogQL over the env's logs; default the last hour, 100 lines. */
      logql(query: string, opts?: { start?: EpochMs; end?: EpochMs; limit?: number; stepMs?: number }): Promise<JsonObject>;
      /** TraceQL over the env's traces: a search, or with `stepMs` a metrics query. */
      traceql(query: string, opts?: { start?: EpochMs; end?: EpochMs; limit?: number; stepMs?: number }): Promise<JsonObject>;
    }

    // ───────── ad spend (22 §9.4) ─────────
    interface AdSpendRow {
      date: string;                 // YYYY-MM-DD, the platform's reporting day
      spend: number;                // in `currency` major units
      currency?: string;            // default: the source's currency
      platform?: string; accountId?: string;
      campaignId?: string; campaignName?: string; adGroupId?: string; adGroupName?: string; adId?: string;
      impressions?: number; clicks?: number;
      platformConversions?: number; platformConversionValue?: number;  // value in `currency` major units (22 §9.8)
      utmSource?: string; utmMedium?: string; utmCampaign?: string; utmContent?: string; utmTerm?: string;
    }
    interface AdSpendGoal {
      key?: string; name?: string; kind?: "event" | "saved" | "table"; revenue?: boolean; customer?: boolean;
      event?: string; filters?: ReadonlyArray<JsonObject>; count?: "total" | "unique";
      valueProperty?: string; currencyProperty?: string; currency?: string;
      table?: string; columns?: Readonly<Record<string, string>>;
      where?: ReadonlyArray<{ column: string; op: "eq" | "neq" | "gt" | "gte" | "lt" | "lte" | "in" | "nin"; value: JsonValue }>;
    }
    interface AdSpendReportQuery {
      dateRange: { from: string; to?: string };
      compare?: "none" | "previous" | "custom"; compareRange?: { from: string; to?: string };
      /** 22 §10.5: linear, time_decay (halfLifeDays, default 7) and position_based (40/20/40) split a conversion's credit. */
      model?: "first_touch" | "last_touch" | "last_non_direct" | "linear" | "time_decay" | "position_based";
      lookbackDays?: number; halfLifeDays?: number;
      goals?: ReadonlyArray<AdSpendGoal>;
      groupBy?: "channel" | "channel_source" | "platform" | "source" | "campaign" | "ad_group" | "ad" | "utm_medium" | "utm_content" | "utm_term";
      splitBy?: "none" | "platform" | "campaign"; interval?: "day" | "week";
      filterTestAccounts?: boolean; includeUnpaid?: boolean; filters?: ReadonlyArray<JsonObject>; limit?: number;
    }
    interface AdSpendReport {
      model: string; groupBy: string; currency: string; goals: ReadonlyArray<JsonObject>; kpis: ReadonlyArray<string>;
      rows: ReadonlyArray<JsonObject>; unattributed: JsonObject | null; unpaid: JsonObject | null; totals: JsonObject;
      series: ReadonlyArray<JsonObject>; coverage: number | null; coverageTarget: number; truncated: boolean;
      truncatedCounts: { conversions: number; touchpoints: number }; halfLifeDays: number;
      splitBy: string; timezone: string;
    }
    interface AdSpendFix {
      id: string; kind: string; safe: boolean; title: string; op: string | null; input: JsonObject | null;
      preview: ReadonlyArray<JsonObject>; undo: { op: string; input: JsonObject; from_result: ReadonlyArray<string> } | null;
      page: string | null; params: JsonObject | null;
    }
    interface AdSpendDiagnosis {
      ready: number; total: number;
      readiness: ReadonlyArray<{ key: string; ok: boolean; detail: JsonObject | null; fixes: ReadonlyArray<AdSpendFix> }>;
      sources: ReadonlyArray<JsonObject>; coverage: JsonObject; issues: Record<string, number>;
      detected: ReadonlyArray<JsonObject>; fixes: ReadonlyArray<AdSpendFix>; currency: string; analytics_error: string | null;
    }
    interface AdSpendUtils {
      /** Writes rows to a source (id or name), ≤ 10 000 per call: same (date, campaign, ad group, ad) rows are replaced;
       *  replaceDates also removes the source's other rows of those dates. Needs adSpend: "write". */
      upsert(source: string, rows: ReadonlyArray<AdSpendRow>, opts?: { replaceDates?: boolean }): Promise<{ written: number; rejected: ReadonlyArray<{ index: number; reason: string }> }>;
      /** Spend aggregates in the reporting currency. Needs adSpend: "read". */
      query(q: { from: string; to: string; groupBy?: ReadonlyArray<"platform" | "source" | "campaign" | "ad_group" | "ad" | "date">; sources?: ReadonlyArray<string> }): Promise<ReadonlyArray<JsonObject>>;
      /** ROAS and cost per conversion: spend joined with Ket's attribution per model (ad_spend.report; query and goal keys go
       *  snake_case, top-level result keys camelCase). Goals default to the ad spend settings' goals. Needs adSpend: "read" and insights read. */
      report(q: AdSpendReportQuery): Promise<AdSpendReport>;
      /** Why ROAS is empty or wrong, in one call (ad_spend.diagnose): the readiness checklist (ready of 6), source
       *  health, coverage per platform, the UTM audit's issue counts, platforms with paid traffic and no source, and
       *  typed fixes (a safe fix is an Op call with its undo). Needs adSpend: "read" and insights read. */
      diagnose(q?: { dateRange?: JsonObject }): Promise<AdSpendDiagnosis>;
      /** The UTM audit (ad_spend.audit): typed issues with samples and fixes, the spend campaigns and utm_campaign
       *  values of the map picker, coverage per platform. Needs adSpend: "read" and insights read. */
      audit(q?: { dateRange?: JsonObject }): Promise<JsonObject>;
      /** The script source's script_state: cursors and rotated refresh tokens; ≤ 16 KiB. Needs adSpend: "write". */
      state(source: string): Promise<JsonValue | null>;
      setState(source: string, value: JsonValue): Promise<void>;
    }

    // ───────── annotations (22 §20) ─────────
    interface Annotation {
      id: string; text: string; at: EpochMs; endAt: EpochMs | null; kind: string;
      scope: "project" | "dashboard" | "insight"; scopeId: string | null; env: string | null; tags: ReadonlyArray<string>;
    }
    interface AnnotationsUtils {
      /** A moment (at, default now) or a range (endAt); env defaults to the script's env, null = every env. Needs annotations: "write". */
      create(a: { text: string; at?: EpochMs; endAt?: EpochMs; scope?: "project" | "dashboard" | "insight"; scopeId?: string; env?: string | null; tags?: ReadonlyArray<string> }): Promise<Annotation>;
      /** Visible annotations overlapping from..to, newest first (one page). Needs annotations: "read". */
      list(q?: { from?: EpochMs; to?: EpochMs; kinds?: ReadonlyArray<string>; scope?: string; scopeId?: string; tags?: ReadonlyArray<string> }): Promise<ReadonlyArray<Annotation>>;
      /** Manual and API annotations only; automatic ones are hidden, not edited. Needs annotations: "write". */
      update(id: string, patch: { text?: string; at?: EpochMs; endAt?: EpochMs | null; tags?: ReadonlyArray<string> }): Promise<Annotation>;
      delete(id: string): Promise<void>;
    }

    // ───────── legal (22 §18) ─────────
    interface LegalDocument {
      id: string; number: string; type: string; title: string; status: string;
      partyId: string | null; partyName: string | null; version: number;
      effectiveAt: string | null; expiresAt: string | null; tags: ReadonlyArray<string>;
    }
    interface LegalParty {
      legalName: string; address?: string; country?: string; registrationNumber?: string; vatNumber?: string; website?: string;
      groupType?: string; groupKey?: string;                  // the customer account in Ket it stands for
      contacts?: ReadonlyArray<{ name?: string; email?: string; phone?: string; role?: string }>;
      signatory?: { name?: string; title?: string; email?: string };
    }
    interface LegalSigner {
      role?: "party" | "owner" | "witness" | "cc";            // default party; cc only gets the signed copy
      name?: string; email?: string; title?: string;
      memberId?: string; auto?: boolean;                      // a signing authority instead of name and email; auto: their stored signature
      verification?: "link_and_code" | "link"; accessCode?: string;
    }
    interface LegalEnvelope {
      id: string; status: "sent" | "in_progress" | "completed" | "declined" | "expired" | "voided" | "failed";
      sentAt: string | null; expiresAt: string | null; signedAt: string | null;
      sha256: string | null;                                  // of the signed PDF
    }
    interface LegalUtils {
      /** Documents of the project, newest first (one page, at most 200). party is an lgp_ id. Needs legal: "read". */
      documents(q?: { type?: string; party?: string; status?: string; tag?: string; limit?: number }): Promise<ReadonlyArray<LegalDocument>>;
      /** Issues and renders a document from a template key or id, e.g. "ket-dpa"; party is an lgp_ id or a new counterparty.
       *  Dates are YYYY-MM-DD. Nothing is sent. Needs legal: "write". */
      issue(template: string, o?: {
        party?: string | LegalParty; vars?: JsonObject; title?: string; locale?: string;
        effectiveAt?: string; expiresAt?: string; renewalDays?: number; tags?: ReadonlyArray<string>;
      }): Promise<LegalDocument & { sha256: string }>;
      /** One document by id or number, with the SHA-256 of its current PDF (null before the first render) and its newest
       *  signing request. Needs legal: "read". */
      status(document: string): Promise<LegalDocument & { sha256: string | null; envelope: LegalEnvelope | null }>;
      /** Sends a ready document for signature by email. Only documents of a template a member approved for it
       *  (legal_templates.update script_send: true). Needs legal: "write". */
      send(document: string, o: {
        signers: ReadonlyArray<LegalSigner>; order?: "sequential" | "parallel"; message?: string; locale?: string;
        expiryDays?: number; reminderDays?: number; reminderMax?: number;
        /** "ket" or the id or name of an e-signature integration (default: the project's). embedded: it mails nobody,
         *  your app opens legal_envelopes.signing_url for each signer. */
        provider?: string; embedded?: boolean; returnUrl?: string;
      }): Promise<LegalEnvelope>;
    }

    // ───────── scratchpad (§22) ─────────
    type ScratchKind = "user" | "event" | "flag" | "cohort" | "insight" | "crash" | "session" | "dataset";
    interface ScratchContext { readonly kind: ScratchKind; readonly id: string; readonly data: JsonValue }
    /** Page context of a scratch run, loaded through the read Ops with the caller's permissions. */
    interface ScratchpadUtils {
      /** The `context` the run was started with, loaded; null without one. */
      current(): Promise<ScratchContext | null>;
      /** The run's `args` (null when none). */
      args(): JsonValue;
      /** `usr_…` id */
      user(id: string): Promise<JsonObject>;
      event(uuid: string): Promise<JsonObject>;
      flag(key: string): Promise<JsonObject>;
      cohort(id: string): Promise<JsonObject>;
      insight(id: string): Promise<JsonObject>;
      crash(id: string): Promise<JsonObject>;
      /** The session's events, oldest first (at most 1000; `truncated` past that). */
      session(id: string): Promise<{ id: string; events: JsonObject[]; truncated: boolean }>;
      /** An eval dataset (`dst_…` id or slug) with its first 200 entries in the import format (`truncated` past that). */
      dataset(id: string): Promise<{ dataset: JsonObject; entries: DatasetEntry[]; truncated: boolean }>;
    }

    interface KetError extends Error { readonly code: "deadline_exceeded" | "forbidden_capability" | "unknown_model" | "unknown_client" | "conflict"
      | "rate_limited" | "quota_exceeded" | "connector_error" | "upstream_error" | "invalid_input" | "not_found" | "unavailable"; readonly details?: JsonObject }
  }

  // ───────── Globals ─────────
  function hook<C, R>(options: Ket.HookOptions<C>, handler: Ket.Handler<C, R>): Ket.HookDef<C, R>;
  /** Declare what this script may do. Evaluated at manifest extraction; new capabilities need approval on deploy.
   *  `"all"` requests every capability at its widest level, including ones later Ket versions add (R-26). */
  function capabilities(caps: Ket.Capabilities | "all"): void;
  const events: Ket.EventsApi;
  const users: Ket.UsersApi;
  const sessions: Ket.SessionsApi;
  const cohorts: Ket.CohortsApi;
  const crash: Ket.CrashApi;
  const feedback: Ket.FeedbackApi;
  const krm: Ket.KrmApi;
  const railway: Ket.RailwayHooksApi;
  /** Hooks on your Cloudflare Workers; utils.cloudflare reads the workers, Logpush jobs and edge logs. */
  const cloudflare: Ket.CloudflareHooksApi;
  const ai: Ket.AiApi;
  const flags: Ket.FlagsApi;
  const journeys: Ket.JourneysApi;
  const messaging: Ket.MessagingApi;
  const schedules: Ket.SchedulesApi;
  const jobs: Ket.JobsApi;
  const computed: Ket.ComputedApi;
  const experiments: Ket.ExperimentsApi;
  const http: Ket.HttpApi;
  const webhooks: Ket.WebhooksApi;
  const secrets: Ket.SecretsApi;
  const utils: Ket.Utils;
  const behavior: Ket.BehaviorApi;
  const policies: Ket.PoliciesApi;
  const insights: Ket.InsightsApi;
  const ui: Ket.UiApi;
}
```

Generated `.ket/env.d.ts` (example output of `ket types`):

```ts
declare global { namespace Ket { interface Register {
  events: { "eventId": { plan?: string }; "long_conversation": Ket.JsonObject; "$pageview": { $current_url: string } };
  config: { maxFreeUserDiscount: number; tokenSpendingWarn: number };
  secrets: "alertsWebhook";
  models: "default" | "cheaper" | "getUserHookedIntoProduct__smarterModel";
  clients: "server" | "web" | "ios";
  connectors: { kv: "redis"; main: "postgres" };
  userKv: { suggestedDiscount: number };
  userProps: { plan?: string; email?: string; creation_date?: string };
  flags: { "new-checkout": boolean; "pricing-page": "control" | "a" | "b" };
  computed: { "pricing:discount": number };
  cohorts: "power-users";
} } } export {};
```

CI for the types: `packages/script-types/test/*.test-d.ts` (expect-type assertions). The owner's rewritten examples (§8) and the variant example in §6.2 compile under `tsc --strict` (TypeScript ≥ 5.1, `lib: es2024, dom`) with and without generated types; this was checked against the `.d.ts` above with tsc 5.9. A JSON-schema contract test checks that every ctx field in the `.d.ts` exists in `ctx/*.schema.json`, which is what Elixir builds.

**As built (Milestone B, #54).** `@ket/script-types` is a package: `index.d.ts`, `hooks.json` and the preset `@ket/script-types/tsconfig` (ES2024 + WebWorker libs, strict, `types: ["@ket/script-types"]`). The four §8 examples are `packages/script-types/examples/owner-*.ts` (a test checks they are this plan's text); `test/*.test-d.ts` assert types untyped and with the §7 `env.d.ts` fixture, and a negative test proves misuse fails. `ket types` output comes from Op `script_types.generate` (`GET /api/v1/projects/:project_id/script-types?env_id=`): events (props `Ket.JsonObject`), secrets, clients, connectors (name → kind), computed keys (typed from `value_schema.type`), cohort names, the three project registries and, with `env_id`, the env's flags (key → value type, enum values as a union); every name is a JSON string literal. `models`, `userKv` and `userProps` stay open until the model registry (#138) and a user-property schema exist (`config` is typed from config vars, §15). The `ctx/*.schema.json` contract test is not built (no schema files exist; fixtures are hand-written per ctx type in `@ket/cli/local`). The shim interns snapshot ModelRefs (`requestedModel`, `model`, `conversation.model`) through the registry, so `ctx.requestedModel === ctx.models("default")` holds (§8 example 1).

**Single source rule.** This `.d.ts` is the only script-API declaration in the plan set. Other plans (04 §16, 05 §10.3, 06 §2.9.1) list *requested additions*, never TypeScript of their own. CI job `plan-types` (01 §3.4) extracts every fenced ```` ```ts ```` block from `docs/**/*.md` (plans, guides and the generated references, R-4) that starts with a Ket global (`ai.`, `events.`, `crash.`, `flags.`, `capabilities(`, …) and type-checks it with `tsc --strict --noEmit` against `@ket/script-types` plus a fixture `.ket/env.d.ts`; blocks marked ```` ```ts nocheck ```` are skipped (used only for host/runtime internals such as §4.2).

**Effect wire format (closed set; also listed per hook in `hooks.json`).** Every effect is `{"t":"<family>.<snake_verb>","v":<value>}`; the hook's *return value* travels in `result`, never as an effect. Last write wins per `t` unless noted.

| `t` | `v` | Method | Hooks |
|---|---|---|---|
| `crash.set_priority` | `1..5` | `ctx.setPriority` | crash.report, issueCreated, regressed |
| `crash.add_tags` | `{k:v}` (merged, ≤ 10) | `ctx.addTags` | same |
| `crash.assign` | `"mem_…"` or email | `ctx.assign` | same |
| `crash.ignore` | `{"until_ms":n\|null}` | `ctx.ignore` | same |
| `crash.skip_alerts` | `true` | `ctx.skipAlerts` | same |
| `crash.set_fingerprint` | `["…"]` | `ctx.setFingerprint` | crash.beforeGroup |
| `feedback.set_category` / `feedback.add_tags` / `feedback.set_sentiment` | string / `["…"]` (merged) / a configured sentiment option `value` (06 §3.6; unknown = logged no-op) | `ctx.set*`, `addTags` | feedback.submitted |
| `ai.set_params` | `{"reasoning_effort"?,"max_tokens"?,"temperature"?}` (merged) | `ctx.setParams` | ai.onRequest.initialPickModel, beforeSend |
| `ai.tag` | `{"k","v"}` (accumulated) | `ctx.tag` | sync AI hooks: `ai.onRequest.*`, `ai.conversation.newMessage`/`started`, `ai.onResponse` |
| `ai.set_log_mode` | `"none" \| "metadata" \| "full"` | `ctx.logMode` | same sync AI hooks (04 §12, OD-55) |
| `ai.set_abort_behavior` | `"cancel" \| "drain"` | `ctx.setAbortBehavior` | sync AI hooks before the provider call: `initialPickModel`, `newMessage`/`started`, `beforeSend` (04 §3.6, OD-61) |
| `ai.set_messages` | `[AiMessage]` | `ctx.setMessages` | beforeSend |
| `ai.add_fallback` | `"mdl_…"` (accumulated) | `ctx.addFallback` | beforeSend |
| `ai.block` | `{"status","message"}` | `ctx.block` | beforeSend |
| `ai.conversation.set_model` | `"$$ket:alias=<alias>"` (a ModelRef id, R-27), an alias or `"<provider>/<model>"` | `conversation.setModel` | any hook with `ctx.conversation`; applies to the current request from sync `newMessage`/`started`/`initialPickModel`, else from the next |
| `ai.conversation.set_model_reasoning_effort` | effort \| `null` | `conversation.setModelReasoningEffort` | same |
| `ai.conversation.set_metadata` | `{"k","v"}` (accumulated) | `conversation.setMetadata` | same |
| `ai.conversation.clear_overrides` | `true` | `conversation.clearOverrides` | same |
| `journeys.set_var` | `{"k","v"}` | `ctx.setVar` | journeys.node (R-28; `journeys.next` is gone: the node returns a port) |
| `messaging.cancel` / `messaging.set_var` | `{"reason"}` / `{"k","v"}` | `ctx.cancel`, `ctx.setVar` | messaging.beforeSend |

`result` shapes: `initialPickModel`/`onError` → `{"model":"mdl_…"}` or `{"chain":["mdl_…",…]}` or `null`; `flags.evaluate:*` → `{"variant":"…"}` or `null`; `computed.compute:*` → JSON value; `http.route:*` → `{"status","headers","body"}`; `journeys.node:*` → `{"port","data"}`; `messaging.provider.send:*` → `{"status", …}`; `messaging.provider.callback:*` → `{"events", "response"}`.

**Template variables (R-28).** Message templates and custom-node bindings read a subset of this ctx about the recipient (`user`, the trigger `event`, journey `vars` and `nodes`, `flags`, `offers`, `project`, `env`, `config`, `locale`, `now`, `tz` and `ket.*` link helpers), built by the same ctx builder (`Ket.Scripts.HookUser` and the dispatch ctx assembly) with the same names; secrets, other users, connectors and AI are not exposed. The namespace, filters and escaping rules are specified once, in 05 §11.5.2.

**Direct model inference (R-29).** `ctx.textModelInference(model, request)` and `ctx.embeddingModelInference(model, request)` (bridge op #27) send a full OpenAI Chat Completions / embeddings body through the AI proxy and return the full response object plus `ket` meta (`requestId`, resolved `model`, `provider`, `costMicros`, `droppedParams`, `clampedParams`). `ai.complete` stays the simple form and is built on the same path.
- `model`: a raw `<provider>/<model>` id (direct access on), an alias, a `ModelRef`, or an alias placeholder (R-27, resolved at stage 4b).
- **No streaming in v1**: the bridge is request/response and every hook needs the whole object; `stream: true` is `invalid_input`. Images, audio and video generation are not included (large binary or async outputs); they stay on the proxy API.
- **Pipeline**: 04 §16.1. Routing (stages 1, 2, 4b–7), budgets, rate limits, guardrails, logging (`origin: script`, `script_version`, `invocation_id`, `purpose` = hook id) and spending apply; the script hook stages do not (below).
- **Recursion**: a script-origin request never runs AI script hooks (`ai.conversation.*`, `ai.onRequest.*`, `ai.onResponse`); a `custom` provider's conversion hooks still run, because they are the transport. Inside `ai.provider.*` hooks the op is refused (`forbidden_capability`, reason `recursion`). So calling inference from `ai.onRequest.beforeSend` (for example a guard model) is allowed and cannot loop.
- **Cached hooks** (R-27 `deps`): allowed, exactly like `ai.complete` there. The call itself is never cached; on a cache miss it runs and the hook's output (which may derive from it) is cached under the declared deps, so authors declare every input that should change the answer.
- **Capability**: `ai: ["complete"]` (no new level: the cost and data exposure are those of `ai.complete`).
- **Timeout**: `opts.timeoutMs`, capped by the invocation's remaining deadline minus 10 ms; default that remaining deadline (max 120 s, durable hooks max 10 min). The proxy cancels the upstream call at the timeout and records partial usage (04 §3.5). Request-path sync hooks rarely have the budget; their deploy diff warns when one calls inference.
- **Errors** → `KetError`: unknown model `unknown_model`; bad body, `stream: true`, `n > 1` where unsupported, or strict-mode unsupported params `invalid_input` (`details.reason`, e.g. `unsupported_feature`); budget exhausted `quota_exceeded` (`details.reason: "budget"`); rate limited `rate_limited` (`details.retryAfterMs`); guardrail block `invalid_input` (`details.reason: "guardrail_blocked"`); no healthy target `unavailable`; upstream failure after fallbacks `upstream_error` (`details.status`, `provider`); timeout `deadline_exceeded`. Unsupported params are dropped per 04 §5.3, listed in `ket.droppedParams` and logged as a `warn` line.

Open questions — none. Resolved: `ctx.spending` is always the environment; per-user spending is `ctx.user.spending` (OD-04). `utils.today()` uses the project timezone (OD-07).

Risks
- The API surface is large. Every addition must land in the `.d.ts`, the ctx schema, the shim and `hooks.json` together. The contract test enforces this.

---

**Added (Milestone C, #68).** Global `experiments` (`Ket.ExperimentsApi` in `index.d.ts`): `get`, `list`, `results` (latest stored analysis), `analyze`, `start`, `stop`, `conclude(key, variant, {applyFlag, comment})`, `compute` (the 05 §8.4 engine on statistics the script brings), `power`, `metrics`; each is the bridge op of the same-named Op (`experiments.*`, `metrics.list`), capability `experiments: "read" | "write"` (write for analyze/start/stop/conclude). Objects are the Op outputs (snake_case).
Added (Milestone C, #69): `experiments.readout(key)` (verdict, facts, banners, narrative; read) and `experiments.restart(key)` (write); results carry `banners`, experiments `stop_reason`.

**Added (Milestone C, #151).** Global `policies`: `policies.policy(key)` gets `get()`, `update(patch)` (patch also takes `preset`; `status` waits for the lifecycle Ops of #153), `fit({wait})`, `model(version?)` (`Ket.PolicyModel`, deltas and diagnostics) and `models({limit, after})`, and `policies.list(...)`; each is the bridge op of the same-named Op (`policies.*`). Capability `policies: "read" | "write"` stands for the `experiments:*` permission of those Ops for these calls only (catalog form `{:op, name, permission}`). `assignment`/`explain` answer `unavailable` until #152; the `target`/`decide` hooks are #153.

**Added (R-33, 15 §10).** Capability `insights: "read"` gives `insights.run(id, opts)` (a saved insight's table and meta, run as the script, PII-tagged values masked unless `pii: true`) and `insights.export({insight} | {dashboard}, opts)` returning a `KetFile` (≤ 8 MiB; dashboard exports wait for the async job, so use them from jobs and schedules). They are the bridge ops of `insights.run`, `insights.export` and `dashboards.export` with permission `insights:read` (SQL insights also `sql:read`); `capabilities("all")` includes them.

**Added (Milestone C, #152).** `policies.policy(key)` gains `assignment(user)` (the stored `{flag: variant}` or null),
`explain(user)` (`Ket.PolicyExplain`, the `policies.explain` Op output), `preview({sample, minMarginZ})`, `start()`,
`pause()`, `resume()`, `halt({note})` and `assign({mode, wait})`; `update({status})` now works (`"active"` starts or
resumes, `"paused"` pauses). A user is a `usr_` id, an app user id string, or a user object (`id` and `appId` both
passed: the app id is the bucketing unit).

## 8. The owner's examples in the final API

These four blocks are also CI fixtures (`runtime/test/contract/owner_examples_test.exs`): each runs in real workerd against a mock AI provider, a mock Redis connector and a mock Discord server, and must produce the routing / KV state / HTTP request documented in its comments.

```ts
// 1. Smart model pick — the owner's plain assignment form works as-is.
// Because this script declares ai:["decide"], manifest extraction raises the sync deadline of its
// AI request hooks to 400 ms default / 1000 ms max (§6.2); the deploy diff shows the TTFT cost.
capabilities({ ai: ["decide"] });

ai.onRequest.initialPickModel = async (ctx) => {
  // creation_date mapping (normative): the app-sent property if present, else Ket's first-seen time.
  // ctx.user.id/appId are synchronous; props are prefetched by default for ai.onRequest.* (≤ 5 ms wait).
  const created = utils.time(ctx.user?.props.creation_date) ?? ctx.user?.createdAt;
  if (created !== undefined && created > utils.today() - utils.days(1)) {   // created since the start of yesterday (project timezone)
    return ctx.models("getUserHookedIntoProduct__smarterModel");           // alias from the dashboard
  } else if (ctx.requestedModel === ctx.models("default")) {
    return await utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() });
    // smartDecide resolves undefined on timeout/failure → the requested model is kept
  }
  // returning undefined keeps ctx.requestedModel
};
// Fixture: user with props.creation_date = now-2h → smarterModel; user created 3 d ago + model "default" + decider mock picks "cheaper" → cheaper;
// decider mock sleeps 2 s → requested model, invocation status "ok" (smartDecide undefined), hook p99 ≤ 400 ms.
```

```ts
// 2. Engagement discount. Prefetch avoids a bridge round trip for the KV read.
capabilities({ kv: "write", connectors: { kv: "read" } });

events.event("eventId").trigger = hook({ prefetch: { kv: ["suggestedDiscount"] } }, async (ctx) => {
  // verified: a public-key client can claim any appId; only a Ket user token (01 §4.7) or a server key proves it.
  if (ctx.user?.appId && ctx.user.verified && ctx.userTriggerCount > 10) {   // triggered more than 10 times
    if ((await utils.app.db("kv").get(`plan:${ctx.user.appId}`)) === "free") {   // the customer's own Redis
      await ctx.user.kv.set("suggestedDiscount", (old) =>                         // Ket User Store, CAS updater (idempotent per event uuid)
        Math.min(utils.int(old) + 5, ctx.config.maxFreeUserDiscount));            // capped at the config value (OD-03)
    }
  }
}); // sync (default): this user's later hooked events wait for it, so each sees the previous write (§6.3)
// the app reads suggestedDiscount via GET /c/v1/users/{app_user_id}/kv?keys=suggestedDiscount (sk) or the server SDK
// Fixture: 11 verified events → suggestedDiscount = 5; the same batch replayed to a second node + WAL replay → still 5;
// 11 unverified (pk, no token) events → no write.
```

```ts
// 3. Server crash alert. The webhook URL is a secret; plaintext never enters JS. Sync (default): alert rules wait for it (≤ 5 s).
crash.report = async (ctx) => {
  if (ctx.client === ctx.clients("server")) {
    ctx.setPriority(5);                                                // 1–5, 5 = most urgent (OD-06)
    await utils.discordWebhook(secrets.ref("alertsWebhook"), {         // ref = "https://ket-secret.invalid/alertsWebhook"
      content: "@everyone SERVER CRASHED!",
      allowedMentions: { parse: ["everyone"] },
      files: [utils.file("crash.txt", ctx.crash.fullContent)],
    });
  }
};
// Fixture: secret = "https://discord.com/api/webhooks/1/abc"; mock Discord (DNS-pinned in test) receives one multipart POST
// with payload_json.content and files[0]=crash.txt; effect crash.set_priority=5; a pk-reported crash claiming "server" → no call.
```

```ts
// 4. Long conversations → cheaper model. Sync hook: effects apply to this request and stick for the rest of the conversation.
capabilities({ events: ["long_conversation"] });

ai.conversation.newMessage = async (ctx) => {
  const c = ctx.conversation;
  if (c.length > 10 || c.usage.tokens > 50_000) {
    events.trigger("long_conversation", ctx);   // user detected from ctx; ctx.toJSON() becomes ctx.data in that event's hooks
    c.setModel(ctx.models("cheaper"));          // prompt-cache keys are per provider+model: switching resets cache
    if (ctx.spending.month.tokens > ctx.config.tokenSpendingWarn) {   // environment-wide spending (OD-04)
      c.setModelReasoningEffort("low");
    }
  }
};
// Fixture: request carrying 11 messages → that request and request 12 route to "cheaper" (sync, OD-05); event long_conversation
// stored with data.conversation; env month tokens above tokenSpendingWarn → effort "low" on the same request.
```

Changes against the owner's spec text:
- `util` becomes `utils`.
- `ctx.getUser()` becomes `ctx.user`.
- `.data.creation_date` becomes `utils.time(ctx.user.props.creation_date) ?? ctx.user.createdAt` (app-sent property first, Ket first-seen as fallback); custom user properties are `ctx.user.props.<key>`.
- `utils.today` becomes `utils.today()`.
- `ctx.model(...)` becomes `ctx.models(...)`.
- `"5"` becomes `5`.
- `lenght` becomes `length`.
- `setModelReasoningEffort` is kept (owner's name is canonical).
- Discord `message`/`attachments` become `content`/`files`; `toDiscordWebhookFile` becomes `utils.file`.
- `ctx.config.alertsWebhook` (plain config) becomes `secrets.ref(...)`, so the webhook URL stays out of logs; a config var still works if the owner prefers it. No capability line is needed (R-1: any host, any project secret).
- Example 1: `created < today − 1 day` becomes `created > today − 1 day`: **newer** users get the smarter model (OD-02, owner typo).
- Example 2: `Math.max` becomes `Math.min`, so `maxFreeUserDiscount` is a cap (OD-03). It adds `ctx.user.verified` (end-user identity, 01 §4.7).
- Example 4: `newMessage` is sync, so the switch applies to the message that crosses the threshold (OD-05). `ctx.spending` is the environment (OD-04); a per-user guard would read `ctx.user?.spending.month.tokens`.
- Un-awaited calls in the originals are still completed (§4.4).

Open questions — none (OD-02, OD-03, OD-04, OD-05 answered).

Risks — none beyond §7.

As built (#127): the fixtures live in `packages/script-test/test/owner-examples.test.ts` (not `runtime/test/contract/owner_examples_test.exs`): the four `packages/script-types/examples/owner-*.ts` files run in real workerd (the npm `workerd` binary) with `@ket/script-test` mocks for the AI decider, the Redis connector (`mockConnector`), the User Store and Discord (`mockFetch`), and assert the routing, `suggestedDiscount` state (5, still 5 after a replay, no write when unverified) and the multipart Discord request. Examples 1, 3 and 4 also run deployed on the server (`ai_routing_test.exs`, `crashes/owner_example_3_test.exs`, `ai_conversations_test.exs`, tag `:owner_example`). CI job `owner-examples` (`.github/workflows/ci.yml`, `jobs=owner-examples`) runs both; like every job it is started by hand (`workflow_dispatch`), not by a path filter.

---

## 9. Build, versioning, deployment, canary, rollback

### 9.1 App-DB DDL (Postgres shown; SQLite per 01 §5.3)

```sql
CREATE TABLE scripts (
  id            uuid PRIMARY KEY,                 -- scr_
  project_id    uuid NOT NULL REFERENCES projects(id),
  slug          text NOT NULL,
  name          text NOT NULL,
  description   text,
  runtime       text NOT NULL CHECK (runtime IN ('js','elixir','external')),  -- external: a workflow URL handles eligible hooks (12 §5, R-30)
  origin        text NOT NULL CHECK (origin IN ('dashboard','cli','agent','template','git')),
  created_by    text NOT NULL,                    -- actor id
  inserted_at   timestamp(6) NOT NULL,
  updated_at    timestamp(6) NOT NULL,
  deleted_at    timestamp(6),
  UNIQUE (project_id, slug)
);

CREATE TABLE script_versions (
  id              uuid PRIMARY KEY,               -- scv_
  script_id       uuid NOT NULL REFERENCES scripts(id),
  project_id      uuid NOT NULL,
  number          integer NOT NULL,               -- 1,2,3… per script
  status          text NOT NULL CHECK (status IN ('building','ready','failed')),
  api_version     text NOT NULL,                  -- '2026-11'
  compat_date     text NOT NULL,                  -- workerd compatibilityDate baked into WorkerCode
  bundle_sha256   bytea,                          -- 32 bytes; storage key script-bundles/<hex> (js: bundle; elixir: archive of compiled .beam files)
  bundle_bytes    integer,
  source_sha256   bytea,                          -- source archive (zstd tar) in storage
  sourcemap_sha256 bytea,
  manifest        jsonb NOT NULL DEFAULT '{}',    -- {hooks:[…], capabilities:{…}, schedules:[…]}
  deps            jsonb NOT NULL DEFAULT '{}',    -- js: npm lock {"<pkg>": {"version":"x.y.z","files":{"<esm.sh path>":"<sha256>"}}} (§9.2)
  diagnostics     jsonb NOT NULL DEFAULT '[]',    -- tsc/esbuild messages
  message         text,                           -- commit-style message
  git_sha         text,                           -- commit that introduced this version (§21)
  tree_sha        bytea,                          -- git tree of scripts/<slug>/ (SHA-1, 20 bytes); versions dedupe by (script_id, tree_sha), §21.4
  elixir_module   text,                           -- elixir only: generated namespace 'Elixir.KetHooks.V<scv hex>' (§13)
  created_by      text NOT NULL,
  inserted_at     timestamp(6) NOT NULL,
  UNIQUE (script_id, number)
);

CREATE TABLE script_hooks (                       -- denormalized manifest, for dispatch snapshots and UI
  script_version_id uuid NOT NULL REFERENCES script_versions(id),
  hook_id           text NOT NULL,                -- 'events.trigger:signup', 'events.trigger.background:signup'
  durable           boolean NOT NULL DEFAULT false, -- .background ids with durable:true, and always-durable families
  timeout_ms        integer NOT NULL,
  priority          integer NOT NULL DEFAULT 100,
  options           jsonb NOT NULL DEFAULT '{}',  -- when, sample, prefetch, maxAttempts, onError, catchUp, needs
  PRIMARY KEY (script_version_id, hook_id)
);

CREATE TABLE script_deployments (
  id                 uuid PRIMARY KEY,            -- dpl_
  env_id             uuid NOT NULL REFERENCES environments(id),
  script_id          uuid NOT NULL REFERENCES scripts(id),
  script_version_id  uuid NOT NULL REFERENCES script_versions(id),
  track              text NOT NULL CHECK (track IN ('stable','canary')),
  branch             text NOT NULL DEFAULT '',    -- '' = the env set (env/<env> branch); else a branch deployment routed by branch flags (§21.7); canary only with ''
  rollout_bp         integer NOT NULL DEFAULT 10000 CHECK (rollout_bp BETWEEN 0 AND 10000),  -- canary share (basis points)
  status             text NOT NULL CHECK (status IN ('active','paused','superseded','rolled_back','quarantined')),
  granted_caps       jsonb NOT NULL,              -- capabilities approved for this deployment
  auto_rollback      jsonb NOT NULL DEFAULT '{}', -- {max_error_rate_x:2, min_invocations:200, p99_x:2, steps:[5,25,50,100], step_every_s:600}
  previous_id        uuid,                        -- deployment it replaced (rollback target)
  reason             text,
  created_by         text NOT NULL,
  approved_by        text,                        -- member who approved capability escalation / prod gate
  inserted_at        timestamp(6) NOT NULL,
  ended_at           timestamp(6)
);
CREATE UNIQUE INDEX script_deployments_one_active
  ON script_deployments (env_id, script_id, track, branch) WHERE status IN ('active','paused');   -- partial index: PG + SQLite ok

CREATE TABLE script_schedules (                   -- materialized from manifest on deploy
  env_id        uuid NOT NULL,
  script_id     uuid NOT NULL,
  name          text NOT NULL,
  cron          text NOT NULL,
  timezone      text NOT NULL,
  enabled       boolean NOT NULL DEFAULT true,    -- per-env toggle from dashboard
  catch_up      boolean NOT NULL DEFAULT false,
  next_run_at   timestamp(6) NOT NULL,
  last_run_at   timestamp(6),
  PRIMARY KEY (env_id, script_id, name)
);
CREATE INDEX script_schedules_due ON script_schedules (next_run_at) WHERE enabled;
```

As built (Milestone B, #52): migration `20261125100000_create_scripts`. `UNIQUE (project_id, slug)` is a partial index over live scripts (`deleted_at IS NULL`), so a deleted slug can be reused; `script_deployments_one_active` also covers `quarantined` (a quarantined row still holds the slot until resumed or replaced); `script_versions.build_ms` was added; the `rollout_bp` CHECK is inline on both dialects.

### 9.2 Build pipeline (`Ket.Scripts.Build`, Op `script_versions.create`)

Every authoring path (dashboard editor, agent, `ket scripts push`, templates) sends the same input: source files (entry `index.ts`, ≤ 1 MB of own source) plus an optional `package.json` whose `dependencies` give version ranges. There is no prebuilt-bundle upload; the server always builds, so every version has one reproducible recipe. Elixir scripts (`runtime='elixir'`) take the path in §13 instead of steps 2–6.

1. Insert `script_versions(status='building')`. Return `202` with the id. Dashboard, agent and CLI wait on PubSub `scv:<id>`.
2. **Resolve npm imports** (`Ket.Scripts.Deps`, OD-76). Any package is allowed:
   1. List bare specifiers with a first esbuild pass (`--bundle --packages=external --metafile`). `node:*` built-ins are left to workerd's `nodejs_compat`; `cloudflare:*` stays external.
   2. Range per package: `package.json` if declared, else `latest`. If the upload carries a lock (`ket dev` writes one, §15.2) or the script's previous version locked the package, and the lock still satisfies the range, the lock is reused, so a rebuild never upgrades silently; "Update dependencies" in the editor and `ket scripts push --update-deps` re-resolve.
   3. `GET $KET_ESM_URL/<pkg>@<range>?target=es2024` (default `https://esm.sh`) follows the redirect to the exact version. The resolver then fetches every module that file imports by absolute esm.sh path, recursively, and writes them under `<tmp>/deps/` with those imports rewritten to relative paths. Each file's sha256 is recorded in `script_versions.deps`.
   4. Fetched files are cached content-addressed in `Ket.Storage` (`script-deps/<sha256>`, index by URL), so other scripts and rebuilds do not refetch. Limits: 500 files, 20 MB fetched, 30 s total. esm.sh unreachable and not cached → `failed` with a diagnostic naming the package. Air-gapped installs point `KET_ESM_URL` at a self-hosted esm.sh.
   5. Pinned at version creation: a version's deps never change after it is `ready`, and replay/rollback reuse its bundle. The runtime never fetches modules.
   6. As built (Milestone B, #52, `Ket.Scripts.Deps`): the lock per package is `{version, range, entries: {specifier: esm path}, files: {esm path: sha256}, types}`. A redirect to an exact version is not followed while resolving (its target is loaded through the cache like every other file); when esm.sh answers the range URL with a stub instead (current esm.sh), the version is read from the module paths it imports. The URL index only holds URLs naming an exact version (immutable); a locked rebuild reads every file from `script-deps/<sha256>` and needs no network, a file whose bytes differ from the lock is an integrity error, and an exact URL missing from the cache is refetched and checked against the lock. Fetched modules are written as `deps/<16 hex of sha256(path)>.mjs` with a `// esm.sh <path>` first line; their absolute, same-origin and relative imports are rewritten to those names. esbuild resolves each imported specifier through an exact `--alias`. Tests use a local fake esm.sh (`test/support/fake_esm.ex`), never the internet.
3. Bundle: `esbuild index.ts --bundle --format=esm --platform=neutral --target=es2024 --sourcemap=external --metafile --define:KET_API_VERSION=… --external:cloudflare:* --alias:<pkg>=./deps/<entry>…`, then wrap with `__ket_main.js` (imports `@ket/script-runtime@<api_version>`, vendored in the release under `priv/runtime/script-runtime/<api_version>.js`). This runs under `MuonTrap.cmd` with a 10 s timeout and 512 MB memory.
4. Type-check (advisory) with the TS 7 native binary: `tsc --noEmit -p <tmp>/tsconfig.json` against `@ket/script-types`, generated env types and the `.d.ts` files esm.sh serves for each package (`X-TypeScript-Types` header) (verified: `X-TypeScript-Types`; as built it is recorded in the lock but not fetched yet, npm packages type-check as `any` through an ambient `declare module`). Timeout 10 s. Diagnostics are stored, and type errors are warnings unless the project setting `scripts.require_typecheck=true`. The binary is extracted from `@typescript/typescript-linux-<arch>` into the image (`KET_TSC_BIN`). Verified: `@typescript/typescript-linux-<arch>@7.0.2` ships the native binary at `package/lib/tsc` beside its `lib.*.d.ts`; the image extracts `package/lib` to `/opt/tsc/lib` (`KET_TSC_BIN=/opt/tsc/lib/tsc`).
5. Size check: bundle ≤ 10 MB (workerd hard limit 64 MiB). Source map ≤ 20 MB.
6. Store the content-addressed bundle (`Ket.Storage`, `script-bundles/<sha256>`, immutable) and prime `BundleCache` on this node.
7. **Manifest extraction**: on a sandbox-pool process, call `/manifest` with key `scv_<id>:<sha12>`. Module evaluation runs the registrations and the `capabilities()` call. It returns `{hooks:[{id, options}], capabilities, schedules:[{name, cron, tz}]}`. Each hook id (sync or `.background`) must exist in `HookCatalog`, the options must be in range (`durable` only on `.background` ids), and keyed names must be valid. The load has a 2 s limit; top-level `await` and any I/O at module scope (bridge disabled) are rejected.
8. `status='ready'` with manifest, deps and diagnostics, write `script_hooks`, audit. On any failure: `status='failed'` + diagnostics.

As built (Milestone B, #52, `Ket.Scripts.Build`): `script_versions.create` returns the `building` version; the build runs in a task on the node that took the Op (`Ket.Scripts.Build.Tasks`) and broadcasts `{:script_version, id, :ready | :failed | :done}` on `scv:<id>` (`:done` once the advisory type-check is attached); `script_versions.get` takes `wait_ms` (≤ 60 s) to long-poll a building version. The module map is `__ket_main.js` (imports `__ket_runtime.js`, the vendored shim of the version's `api_version` from `server/priv/runtime/script-runtime/<api_version>.js` built by `pnpm --filter @ket/script-runtime build`, then `script.js`, and re-exports the shim's entrypoint) with `compatibilityDate` (and `compatibilityFlags: ["nodejs_compat"]` when the script imports `node:*`), which the host now honours per version. Sources are stored as zstd JSON (`script-sources/<sha256>`), not a tar, so `script_versions.diff` reads them directly. Manifest extraction runs `Ket.Scripts.Runtime.manifest/2` on a sandbox process (a default one when the sandbox pool is empty), locally or on a `scripts` node over `:erpc`, under the watchdog with a 2 s deadline. `when` is stored and reported as a warning; it is not evaluated until the KEX engine takes hook ctx (05 cross-dependency). A `building` row older than 15 min with no running build is reported `failed` (interrupted). The 512 MB memory cap needs a delegated cgroup and is not applied; the 10 s timeout is. Elixir scripts are refused until #60.

Budget: steps 3+6+7 p99 ≤ 1.5 s for a 1 MB bundle; step 2 adds ≤ 50 ms when every dep is cached, and the esm.sh fetch time otherwise. Type-check runs in parallel and does not block `ready` (diagnostics are attached when done).

### 9.3 Deploy sequence (`scripts.deploy`)

```
member/agent/CI ─► Ops.run("scripts.deploy", actor, {env_id, script_id, version_id, track: stable|canary, rollout_bp?})
 1. authz scripts:deploy; Op confirm: :production (agent/MCP → confirmation_required)
 2. cap diff = manifest.capabilities − currently granted_caps(env, script)
      non-empty → requires scripts:grant (member) → else 403 / confirmation_required{diff}
 2b env protection (01 §4.5): the env requires approval → write the commit on env/<env> (§21.4), create a
      deploy request (dpr_, status pending) and return {deploy_request, ready: false}; steps 3–6 run when a
      second member approves (deploy_requests.approve). Same gate for git pushes, remotes and branch routing
 3. tx (≤ 50 ms):
      supersede current active row (same track) → status 'superseded', ended_at
      insert script_deployments(active, granted_caps = manifest caps, previous_id)
      upsert script_schedules from manifest (remove stale names)
      environments.config_version += 1 ; audit_entries
 4. after commit: PubSub cfg:<env_id> {:cfg_changed, :scripts, v}  +  deploy:<env_id> {dpl_id, version_key}
 5. every node: Ket.Scripts.Registry reloads {:scripts, env_id} snapshot (≤ 10 ms debounce)
    scripts nodes: Prewarmer loads version_key on its top-2 procs
 6. Op returns {deployment, ready: true} when local prewarm done; `ket scripts deploy --wait` polls status
```

In-flight invocations finish on the version they started on. New invocations use the new snapshot. There is no mixed state within one invocation.

As built (Milestone B, #52, `Ket.Scripts.Deployments`): the escalation is computed against the env's live stable grant (for both tracks); agent/MCP actors always get `confirmation_required` with `details.capabilities`, other actors without `scripts:grant` get `forbidden` with the same details; `approved_by` records the granting member. The registry (`Ket.Scripts.Dispatch.reload/1` reads `Ket.Scripts.Deployments.fetch/1` by default) is compiled from active rows: per script its stable deployment, or its canary alone when the stable one is paused or quarantined; a canary target is set per hook only when the canary version registers that hook (hooks only the canary registers wait for promotion). The registry version is the env's `config_version`. `ready: true` in the result means committed, the registry installed on every connected node, and the prewarm of the version on its top-2 processes on every `scripts` node attempted (bounded 5 s). Step 2b (protected environments, deploy requests) arrives with #159; `script_deployments.list` (env history, filters script/status/track) was added. Deploy events: `deploy:<env_id>` `{:script_deployed, env_id, dpl_id, version_key}` and `cfg:<env_id>` `{:cfg_changed, :scripts, version}`.

### 9.4 Capability model

- `capabilities({...})` in code is the request. `granted_caps` on the deployment is the approval.
- Bridge op bits and fine-grained grants come from `granted_caps` ∩ the hook variant's allowlist. For example, `flags.set_state` is denied in request-path sync hooks.
- Escalation requires `scripts:grant`. Holders by default: `project_admin`, org `owner` and `admin`.
- Removing capabilities needs no approval.
- Coarse permissions per capability: `kv`/`users`/`computed`/`flags`/`experiments`/`policies` at their level, `events` → `events:write`, `connectors` → `connectors:read|write`, `ai: decide` → `ai:read`, `ai: complete` → `ai:write` (also covers `textModelInference`/`embeddingModelInference`, R-29), `jobs` → `jobs:write`, `offers` → `offers:write`, `journeys` and `messaging` → **`messaging:send`** (R-28; was `messaging:write`: enrolling or messaging an end user is a send), `pii` → `pii:read`.
- `capabilities("all")` is stored as `{"all": true}` in the manifest and in `granted_caps`. Every fine-grained check passes for it (events `"*"`, every connector `"write"`, `flags: "write"`, both AI modes, `jobs`, `offers`, `journeys`, `messaging`, raw PII), and so does any capability a later Ket version adds; the hook-variant allowlist still narrows it. Going from any object to `"all"` is an escalation shown as "+ all capabilities (current and future)"; going from `"all"` to an object is a removal (R-26).
  - As built (Milestone F, #208): the shim's `capabilities("all")` stores `{all: true}`; `Ket.Scripts.Capabilities.validate/1` takes `"all"` or `{all: true}` alone (any other key next to `all`, `all: false` or another string is an error). `escalation/2` labels it `all capabilities (current and future)` (the dashboard prefixes `+ ` / `- ` like every diff line), `grants/1` gives every coarse permission of the bridge catalog plus each capability's widest grant (`connectors:write`, `pii:read`, both AI modes, ...), `decide?/1` counts it as `ai: ["decide"]` (manifest timeouts and the registry's `decide`), and `Bridge.Grants` passes every check and gives write on every connector (still `:read` in `scripts.test` and read-only scratch). The local runtime of `@ket/script-test` honours it the same way. The dashboard shows an "all capabilities" tag on the script list, the script header and the version page.
- [added] (#413) `ketPeers: {name: "read" | "write"}` → `ket_peers:read|write`, checked per peer like `connectors`; `obs: "read"` includes `metrics: "read"` (`obs.promql`). `"all"` covers both.
- The dashboard shows the diff ("+ connectors.main: write, + ai: decide").
- Capabilities are least privilege for a trusted team (R-1): they catch a script that touches more than its author meant, and make agent-written deploys reviewable. Hosts and secrets are not capabilities (§5.5, §11).
- **As built (Milestone B, #53).** The fine-grained half runs on every bridge call in `Ket.Scripts.Bridge.Grants`, after the catalog's coarse permission: when the invocation context carries `grants` (the deployment's approved manifest, the handler target's `grants` field, set from `script_deployments.granted_caps`), `events.trigger` needs the event name in `events` (or `"*"`), `appdb.query` needs the connector in `connectors` (its level decides read vs write), `flags.set_state` needs `flags: "write"` (`"override"` allows `flags.override` only), `ai.smart_decide` / `ai.complete` / `ai.prompts.get` need `"decide"` / `"complete"` / `"prompts"` in `ai` (`prompts`, added in Milestone F with 04 §15.1's basic prompts, grants `ai:read`), and `jobs.enqueue`, `offers.*` and `journeys.enroll` need their boolean. Refusals are `forbidden_capability` with `details.capability` (`"events: churn"`). A context without `grants` (contract tests, replay with explicit capabilities) keeps the coarse check only, and connectors fall back to `appdb:<name>:read|write` / `connectors:read|write` in the capability list. The deploy-time escalation gate (`scripts:grant`) is #52's `scripts.deploy`.

### 9.5 Canary and auto-rollback

- **Selection**: with an active canary at `rollout_bp`, the invocation goes to the canary if `murmur3(env_id ‖ script_id ‖ (user_id ‖ anonymous_id ‖ trigger_id)) mod 10000 < rollout_bp`. This is sticky per user, so a user never flips between versions mid-session.
- **`Ket.Scripts.Jobs.CanaryMonitor`** (Oban, unique per deployment, every 30 s) queries CH:

  ```sql
  SELECT version_id, count() n, countIf(status != 'ok') / n AS err, quantile(0.99)(wall_us) AS p99
  FROM ket.script_invocations
  WHERE env_id = {env:UUID} AND script_id = {scr:UUID} AND ts > now() - INTERVAL 10 MINUTE
  GROUP BY version_id
  ```

  - If canary `n ≥ min_invocations` and (`err > max(stable_err × 2, stable_err + 0.01)` or `p99 > stable_p99 × 2`), then **auto-rollback**: canary → `rolled_back`, actor `system`, audit, alert, PubSub.
  - Otherwise, if `steps` are configured and `step_every_s` has elapsed, advance `rollout_bp`.
  - At 100 %: **promote** = the canary becomes stable (one tx: old stable `superseded`, canary row `track='stable'`).
- **Manual rollback** (`scripts.rollback {env, script, to_version?}`): a new stable deployment of `to_version` (default: `previous_id`'s version). The current one becomes `rolled_back`. Same path as deploy. Budget p99 ≤ 2 s until all nodes run it (P8 + prewarm).
- **Pause** (`scripts.pause`): status `paused`; the dispatch snapshot skips it. Used by quarantine (§3.4).
- As built (Milestone B, #52): the watchdog's `[:ket, :scripts, :quarantine]` event (version key `scv_<id>:<sha12>:<env_id>`) marks that version's active deployments in that env `quarantined` (actor `system`, audit op `scripts.quarantine`, telemetry `[:ket, :scripts, :deployment, :quarantined]`); `scripts.resume` reactivates a paused or quarantined deployment and releases the runtime quarantine on every scripts node. `scripts.rollback {track: canary}` ends the canary. The 2 s budget harness is `server/bench/scripts_deploy_rollback.exs` (run on request only). Canary steps and auto-rollback (`CanaryMonitor`) are #58; `auto_rollback` is validated and stored.
- As built (Milestone B, #58, `Ket.Scripts.Canary`, `Ket.Scripts.Jobs.CanaryMonitor`): every canary is monitored, with `auto_rollback` merged over the defaults `{enabled: true, max_error_rate_x: 2, min_invocations: 200, p99_x: 2, p99_floor_us: 1000, steps: [], step_every_s: 600}` (`enabled: false` turns the monitor off; steps only when configured). The window starts at the later of now − 10 min and the canary's creation (old rows of a redeployed version never count); `filtered` rows (per-minute aggregates) are left out. Decided: below `min_invocations` the canary holds, so a step needs evidence too (a canary nobody calls is never promoted automatically); the p99 rule needs `min_invocations` on stable as well and the canary p99 more than `p99_floor_us` above stable's; with no stable traffic the error limit is 1 %. A step goes to the next configured percent above the current share; a step to 100 % (or past the last step when it is 100) is the promotion. The step clock is the new column `script_deployments.rollout_at` (null = `inserted_at`). The job is unique per deployment (args `dpl`), queue `default`, inserted 30 s after a canary deploy commits, and snoozes 30 s while the canary holds (also while ClickHouse is unavailable, or the canary is paused or quarantined); a per-minute cron sweep re-inserts it for every live canary, so a lost job never leaves a canary unwatched. Verdicts run as actor `system` in one transaction that re-checks the row: audit ops `scripts.canary_rollback` / `scripts.canary_step` / `scripts.canary_promote` (changes carry the reason), telemetry `[:ket, :scripts, :canary]` (`outcome`, metric `ket_scripts_canary_total{outcome}`), PubSub `deploy:<env_id>` `{:script_canary, outcome, env_id, dpl_id, reason}`, a warning log on rollback, and as the alert the env's webhook events `script.canary_rolled_back` / `script.canary_stepped` / `script.canary_promoted` (object: deployment, script and version ids, `rollout_bp`, `outcome`, `reason`). Added: a quarantine (§3.4) sends `script.quarantined` per deployment the same way. Added: `scripts.promote {rollout_bp < 10000}` sets the canary share by hand (a manual step; restarts the step clock), and the read Op `scripts.canary_status` returns the per-version window stats, the effective policy and the verdict the next check would apply.

### 9.6 API-version compatibility

`@ket/script-runtime` versions are vendored per `api_version`. The release supports the 4 most recent (≈ 1 year). Versions built on an expiring `api_version` show a deprecation banner 90 days before removal. The workerd `compat_date` is stored per version so a runtime upgrade does not change old versions' semantics.

As built (Milestone B, #52): the vendored runtimes are the `server/priv/runtime/script-runtime/*.js` files compiled into `Ket.Scripts.Build` (`api_versions/0`, newest first; `2026-11` today, a vitest fails when the file is stale); `script_versions.create` takes `api_version` (default the newest). The bundle carries `compatibilityDate`, which the host passes to the loader instead of its own. The deprecation banner is UI (#101).

Open questions — none. Resolved: npm imports in every authoring path, through esm.sh, any package, pinned at version creation (OD-76).

Risks
- The manifest is extracted by executing module scope in the sandbox. A module-scope infinite loop (a bug, or an npm package doing work at import) is killed by the sandbox watchdog, and the version is marked `failed`; production processes are not affected.
- esm.sh is a build-time dependency. A public esm.sh outage blocks new versions that need uncached packages (deploys of existing versions are unaffected). Mitigation: the content-addressed cache and `KET_ESM_URL` for a self-hosted mirror.

---

## 10. Durable execution (Oban + WAL)

### 10.1 Paths

| Trigger | Durable mechanism | Volume |
|---|---|---|
| `events.trigger.background:<n>` with `durable: true` | `Ket.Scripts.Dispatch.WalConsumer` runs **on each edge node, over that node's local WAL** (the WAL is node-local disk; the `scripts` role cannot read it in the Helm split, 01 §10.2). It reads events with durable subscriptions, forwards each invocation to the user's shard owner / a `scripts` node with `Ket.Cluster.call(:scripts, …)`, and advances its own checkpoint after completion or after a failure has been handed to Oban. Restart → resumes at checkpoint (at-least-once; KV writes stay effectively-once via `idem`, §6.3) | up to the ingest rate, with no DB row per event |
| Hook consumer over budget | **Separate retention budget**: the WAL keeps a per-segment ref-count for the batchers and the hook consumer independently. The hook consumer may pin at most `KET_SCRIPTS_WAL_HOOK_MAX_BYTES` (2 GiB) or `KET_SCRIPTS_WAL_HOOK_MAX_LAG_S` (3600 s). Over budget, it reads the pinned range and **spills** unprocessed durable invocations to Oban (`Oban.insert_all`, 500 per insert, queue `scripts_spill`), then releases the segments. If Oban insert also fails (app DB down), it drops with `ket_scripts_hook_dropped_total{env}` and an alert. It never blocks segment deletion for the batchers and never pushes the WAL toward the 80 % ingest-503 threshold (02 §6.6) | spill only under backlog |
| Failed durable invocation (any trigger) | Oban job `Ket.Scripts.Jobs.Invoke`, queue `scripts` | failures only |
| `jobs.enqueue` | Oban `Ket.Scripts.Jobs.Invoke` (`hook: jobs.run:<name>`) | script-driven |
| Cron | `Ket.Scripts.Jobs.Scheduler` (Oban cron every minute, 01 §7.5) selects due `script_schedules` with keyset pagination, inserts `Invoke` jobs with `unique: [keys: [:schedule_key], period: 120]` where `schedule_key = env:script:name:<minute>`, and advances `next_run_at` | ≤ 1/min per schedule |
| `webhooks.receive` | request body ≤ 1 MB persisted (≤ 48 KB inline, else `Ket.Storage`) as an Oban job before the 202 | external rate, rate-limited per endpoint; requests naming no live endpoint are rate-limited per IP (5/s, burst 20) |
| Other `.background` hooks with `durable: true` (AI, crash, feedback, users, sessions) | Oban insert at the call site (`Oban.insert_all` batched every 50 ms by `Ket.Scripts.Dispatch.DurableBuffer`) | bounded by the Oban insert rate (R6, 01 P25); over it, the buffer sheds with `ket_scripts_hook_dropped_total` |

**As built (Milestone B, #61).** Cron handlers carry `schedule: {cron, timezone, catch_up}` in the env registry; `Ket.Scripts.Jobs.Scheduler` (queue `scripts_cron`, every minute) first loads the registry of any env with a live deployment the node lacks (after a full restart no peer holds one), then syncs `script_schedules` from the registries the node holds (envs whose registry is not loaded are left untouched, so a cold start loses nothing), then fires due rows as `Ket.Scripts.Jobs.Cron` jobs (queue `scripts`, 5 attempts, dead letters) unique on `schedule_key = env:script:name:<occurrence ISO>` in every state for a day, and compare-and-sets `next_run_at`; the key is also `ctx.invocation.idempotencyKey`. An occurrence more than 120 s late is skipped unless `catchUp`, which fires missed occurrences at most 100 per schedule and tick. Time zones are IANA names (dependency `tz`); DST gaps run at the first instant after, repeated hours once. Expressions are Oban's five-field grammar (`@reboot` and never-matching dates rejected at install, and already when the manifest is built, so one bad schedule cannot block the env's registry). A paused or quarantined script keeps its rows (toggle, last run); they do not fire and their occurrences pass until it is resumed. A redeploy with an unchanged cron and zone keeps `next_run_at`.

As built (Milestone B, #51):
- `Ket.Scripts.Dispatch.WalConsumer` is a budgeted consumer of the edge's `Ket.Ingest.WAL.Log` (checkpoint `scripts_hooks`), started inside the WAL pipeline under a `:transient` supervisor (10 restarts / 60 s, then it stays down rather than restarting the pipeline). The "per-segment ref-count" is the log's `budgeted: [{name, cap}]` option: a budgeted checkpoint never counts for the 80 % ingest gate, and truncation stops waiting for it once more than `cap` (twice `KET_SCRIPTS_WAL_HOOK_MAX_BYTES`) lies past it, so even a dead consumer cannot hold segments; records lost that way are reported (`[:ket, :scripts, :wal_consumer, :lost]`).
- The byte budget is measured from the consumer's checkpoint to the WAL head, the lag from the oldest record with an unfinished invocation (its `received_at`). Over either, running invocations are stopped and, with the queued ones and the whole unread range up to the head, inserted into `scripts_spill`; a failed insert drops them with `ket_scripts_hook_dropped_total{env, reason}`. A failed first attempt goes to queue `scripts` after 10 s with `a0: 1`, so `ctx.invocation.attempt` keeps counting. At most 256 invocations run at once per edge node; a fresh consumer starts at the WAL head (no replay of history); with no durable event hook in any env it does not read the WAL.
- `Oban.insert_all` does not apply `unique`, so a re-spilled invocation may run twice (at-least-once; bridge writes dedupe by the idempotency key). Retries take the args' deployment while the registry still lists it (stable or canary), else the script's current stable; no handler for the script → `{:cancel, :deployment_gone}`. An open breaker snoozes the job 30 s. `script_dead_letters.*` covers both queues.
- An always-durable family fired outside a job (`Dispatch.run/4` or `enqueue/4`) inserts one `Invoke` job per handler of the path and its `.background` alias before returning. Durable effects are validated, not applied yet (no durable call site emits effects). The event ctx is built from the WAL record; `userTriggerCount` and the shard user snapshot arrive with the shard-owner dispatch (#50).

### 10.2 Job shape

```elixir
defmodule Ket.Scripts.Jobs.Invoke do
  use Oban.Worker, queue: :scripts, max_attempts: 5,
      unique: [keys: [:key], period: 86_400, states: [:available, :scheduled, :executing, :retryable, :completed]]

  # args (≤ 64 KB; ctx > 48 KB → "ctx_ref" into Ket.Storage kind script-ctx, 7 d lifecycle):
  # %{"inv" => "inv_…", "key" => "<idempotency key>", "env" => "env_…", "scr" => "scr_…", "dpl" => "dpl_…",
  #   "scv" => "scv_…", "hook" => "jobs.run:sendDigest", "ctx" => %{…} | nil, "ctx_ref" => nil | "…",
  #   "depth" => 0, "t0" => 1763600000000}

  @impl true
  def timeout(%Oban.Job{args: a}), do: Ket.Scripts.HookCatalog.timeout_ms(a) + 5_000
  @impl true
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), 3_600) + :rand.uniform(5)
  @impl true
  def perform(%Oban.Job{} = job), do: Ket.Scripts.Dispatch.run_durable(job)
  # returns :ok | {:error, reason} (retry) | {:cancel, :deployment_gone | :quarantined_no_fallback} | {:snooze, s} (rate-limited)
end
```

- **Version on retry**: retries use `scv` from the args (deterministic) unless that deployment is now `rolled_back` or `quarantined`. In that case they use the env's current active version for the script, and `{:cancel, …}` if there is none.
- **Dead letters**: jobs that exhaust `max_attempts` are `discarded` and kept 30 days (`Ket.Jobs.Prune`, 01 §7.5). No extra table. Ops (the Op grammar has one dot, so the resource is `script_dead_letters`): `script_dead_letters.list` (Oban jobs in `scripts` queue with `state = 'discarded'` and `args.env` the env, keyset by id; hook, attempts and the last errors, never the args), `.retry` (back to `available` with its attempts reset, that job only), `.discard` (deletes the job). Each discard emits telemetry `[:ket, :scripts, :dead_letter]`, which the alerts subsystem can subscribe to (`$script_dead_letter` internal event).
- **[added] Incoming webhook verification presets and endpoint options**: schemes `standard_webhooks`, `stripe`, `github`, `gitlab` (`x-gitlab-token`), `gitea` (`x-gitea-signature`, Forgejo too), `slack` (`v0` signature, 5 min), `shopify` (`x-shopify-hmac-sha256`), `twilio` (HMAC-SHA1 over the public URL and the sorted form parameters), `jwt` (HS256/384/512 bearer, `exp`/`nbf`), `basic`, `hmac`, `none`; `ctx.webhook.verified` is the scheme name. An endpoint may list `allowed_cidrs` (other addresses get the 401 of a bad signature, checked before the body is read) and `handlers` (script slugs; only their `webhooks.receive` handlers run). Every request to a known endpoint gets a delivery log row (`received`, `duplicate`, `rejected` + reason, client IP, body size; never headers or bodies), kept 30 days: Op `incoming_webhooks.deliveries`; `incoming_webhooks.replay` re-runs a received request from its stored job (kept 7 days) as a new job.
- **Idempotency**:
  - `ctx.invocation.idempotencyKey` is stable across retries: `sha256(hook ‖ trigger_id ‖ dpl)` for triggered hooks, the job id for enqueued jobs, `schedule_key` for cron.
  - Bridge writes dedupe as follows:

| Write | Dedupe mechanism |
|---|---|
| `events.trigger` | The event id is UUIDv7 with timestamp `t0` and random bits from `HMAC(key, seq)`, so it is stable across retries. Ingest dedupes by event id (cross-dep). |
| `net.fetch` | The automatic `Idempotency-Key` header (§5.5). |
| `computed.set`, `flags.override` | Last-write-wins; idempotent by nature. |
| `user.kv.cas` with an updater | **Not** idempotent. Documented. Authors check `ctx.invocation.attempt` or store markers. |
| `jobs.enqueue` | Takes `uniqueKey`. |

Open questions — none.

Risks
- WAL-driven durable event hooks hold back WAL truncation for slow scripts. Bound: if the consumer lags more than 10 minutes or 1 GB, events past the bound are converted to Oban jobs (spill), or shed with an alert when Oban is over quota. The ingest plan must expose consumer lag.

---

## 11. Config vars and secrets

```sql
CREATE TABLE config_vars (
  id            uuid PRIMARY KEY,                -- cfg_
  project_id    uuid NOT NULL REFERENCES projects(id),
  key           text NOT NULL,                   -- verbatim, [A-Za-z_][A-Za-z0-9_]{0,63}
  type          text NOT NULL CHECK (type IN ('string','number','boolean','json')),
  description   text,
  default_value jsonb,
  inserted_at   timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, key)
);
CREATE TABLE config_values (
  config_var_id uuid NOT NULL REFERENCES config_vars(id),
  env_id        uuid NOT NULL REFERENCES environments(id),
  value         jsonb NOT NULL,                  -- validated against type; ≤ 16 KB
  updated_by    text NOT NULL, updated_at timestamp(6) NOT NULL,
  PRIMARY KEY (config_var_id, env_id)
);
CREATE TABLE secrets (
  id            uuid PRIMARY KEY,                -- sec_
  org_id        uuid REFERENCES orgs(id),        -- org secret (org-level AI providers, 04 §11): org_id set, project_id NULL
  project_id    uuid REFERENCES projects(id),    -- project secret: project_id set (exactly one of the two)
  name          text NOT NULL,
  description   text,
  inserted_at   timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE NULLS NOT DISTINCT (org_id, project_id, name),
  CHECK ((org_id IS NULL) <> (project_id IS NULL))
);
CREATE TABLE secret_values (
  secret_id     uuid NOT NULL REFERENCES secrets(id),
  env_id        uuid REFERENCES environments(id),    -- NULL only for org secrets (one value, no envs)
  version       integer NOT NULL,
  ciphertext    bytea NOT NULL,                  -- Ket.Vault envelope: AES-256-GCM, per-record DEK
  kid           text NOT NULL,                   -- KEK id
  fingerprint   text NOT NULL,                   -- first 8 hex of sha256(plaintext) for "changed?" UI, never the value
  created_by    text NOT NULL, inserted_at timestamp(6) NOT NULL, revoked_at timestamp(6),
  UNIQUE NULLS NOT DISTINCT (secret_id, env_id, version)
);
```

- Config: `Ket.ConfigVars` builds part of the scripts snapshot: `{v, vars}` = defaults overlaid by env values. It is delivered by reference (§4.3). Mutations bump `config_version`.
- Secrets: `Ket.Secrets` with `Ket.Vault`.
  - Plaintext is decrypted only in the bridge (`secrets.get`, or ref substitution in `net.fetch` and connector credentials), cached in process memory for 60 s, and never written to ETS tables visible to other processes.
  - `secrets.reveal` requires `secrets:reveal` and is audited.
  - Rotation (`secrets.rotate`) adds a version; the old one is kept for 24 h for in-flight work, then revoked.
- Any script in the project may use any project secret (R-1: no per-secret grant). Values are per env, so a staging deployment only ever sees staging values.
- Log redaction: the bridge records every plaintext it returned (`secrets.get`) or substituted (`net.fetch`, connector credentials) within an invocation. That invocation's logs, error messages, `would_do` replay output and ctx captures are scrubbed of those strings (exact match, length ≥ 6) before storage.
- Ops: `config_vars.create/update/delete/set_value`, `secrets.create/rotate/delete/reveal`. Agent and MCP never receive plaintext; `reveal` is excluded from agent tools.
- **As built (Milestone B, #48).** `Ket.Secrets` and `Ket.Vault` (keyring backend) exist with Ops `secrets.create`, `secrets.list` (metadata: per-env version, fingerprint, kid), `secrets.rotate` (`{name, env_id, value}`, next version; the first value is version 1), `secrets.delete` (erases every value; the name can be reused) and `secrets.reveal` (`secrets:reveal`, REST only, audited without the value). Values are 1 byte to 64 KiB of UTF-8, names `[A-Za-z_][A-Za-z0-9_-]{0,63}`. `secret_values` has no primary key, only `UNIQUE (secret_id, env_id, version)` (so org secrets with `env_id` NULL fit later). The 60 s plaintext cache is one GenServer per node (`Ket.Secrets.Cache`), cleared for the project on every change after commit. Redaction: the bridge keeps the invocation's secret values in its registry process's memory and replaces each (≥ 6 bytes, exact match) with `[secret:<name>]` in `log.flush` lines, `invocation.complete` logs and late errors, bridge handler crash reports, and the invoke response's `logs` / `error` / `would_do`; `Ket.Scripts.Bridge.scrub/2` is the hook #57 uses for captures and replay. Bridge op `secrets.get` is live. Not yet: org secrets (#73).
- **As built (Milestone B, #53).** Config vars: `Ket.ConfigVars` with Ops `config_vars.create/list/get/update/delete` (project), `config_vars.set_value/unset_value` (environment scope, so env-restricted keys and the `:production` confirm apply) and `config_vars.resolve` (one env's `{v, vars, clients}` as scripts see it, the app-API form of `config.get`). `value` and `default_value` are stored wrapped as `{"v": value}` (a JSON object column on both dialects); a value is at most 16 KiB of JSON, one environment's whole config at most 64 KiB, at most 500 vars per project; `json` takes any non-null JSON value; a var with neither a default nor a value is `null`. `update` can rename (`new_key`) and retype only when every stored value and the default already fit. `v` is the env's `config_version` (every change bumps it in the same transaction: a definition change in every env of the project, a value in its env). Snapshots are cached per node in ETS `:ket_config_vars` for 10 s and dropped on every node after commit (PubSub `ket:config_vars`); `models` is `[]` until AI aliases exist, `clients` lists the project's client slugs. Secrets: `secrets.rotate` takes `revoke_previous: true` (ends the 24 h grace at once, for a leaked value); the daily `vault.rewrap` job (`Ket.Secrets.Jobs.Rewrap`, 04:41 UTC, also queued by Op `vault.rewrap`) erases revoked versions and re-wraps values still on an old keyring key; Op `vault.status` is the key inventory (01 §13). Connector credentials: see §12.4 (Vault envelopes, secret refs, redaction, rewrap).

Open questions — none. Resolved: `Ket.Vault` uses the env-var keyring (`KET_ENCRYPTION_KEYS`) by default, with KMS/Vault as an option; both ship in v1 (OD-25).

Risks
- A value fetched with `secrets.get` sits in isolate memory, and a script can still put a transformed copy (base64, a substring) into a log line that the exact-match scrub misses. Mitigation: `secrets.ref` is the default in templates and docs, and `get` is only needed for SDKs that want the raw value.

---

## 12. App-DB connectors (`Ket.Connectors`)

### 12.1 Schema

```sql
CREATE TABLE connectors (
  id            uuid PRIMARY KEY,                -- cnn_
  project_id    uuid NOT NULL REFERENCES projects(id),
  name          text NOT NULL,                   -- utils.app.db("<name>")
  kind          text NOT NULL CHECK (kind IN ('postgres','mysql','redis','mongodb','sqlite','clickhouse','http','prometheus','loki','tempo')),  -- the last three are owned by integrations (12 §7.2, R-30)
  inserted_at   timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, name)
);
CREATE TABLE connector_env_configs (
  connector_id      uuid NOT NULL REFERENCES connectors(id),
  env_id            uuid NOT NULL REFERENCES environments(id),
  settings          jsonb NOT NULL,              -- non-secret: host, port, database, tls{mode,ca_pem?}, base_url, headers(non-secret)
  credentials_enc   bytea,                       -- Ket.Vault: password / URL with token / client cert key
  kid               text,
  mode              text NOT NULL DEFAULT 'read_only' CHECK (mode IN ('read_only','read_write')),
  private_network   boolean NOT NULL DEFAULT true,    -- OD-29: private ranges allowed by default; project admin can turn off
  pool_size         integer NOT NULL DEFAULT 3 CHECK (pool_size BETWEEN 1 AND 10),
  max_concurrency   integer NOT NULL DEFAULT 20,       -- queued callers per node before connector_busy
  statement_timeout_ms integer NOT NULL DEFAULT 2000,
  status            text NOT NULL DEFAULT 'untested' CHECK (status IN ('untested','ok','failing','disabled')),
  last_tested_at    timestamp(6), last_error text,
  updated_by        text NOT NULL, updated_at timestamp(6) NOT NULL,
  PRIMARY KEY (connector_id, env_id)
);
```

Connectors are defined at the project level (name and kind). Credentials and targets are per environment, so staging points at the staging DB. The `utils.app.db("main")` name is the same in every env.

### 12.2 Pooling and execution

- `Ket.Connectors.Supervisor` (DynamicSupervisor) runs one pool per `{connector_id, env_id, cred_version}` per node. Pools start lazily on first use and stop after 10 min idle (01 §13).
- Registry `Ket.Connectors.Registry`. A credential change bumps `cred_version`; the old pool drains.
- Each pool fronts a bounded queue (`max_concurrency`). Above it → `connector_busy` (`rate_limited`) immediately; scripts never pile up behind a slow customer DB.
- Per-connector circuit breaker: 5 consecutive connect failures → open 30 s → `status='failing'` + alert.
- Result caps: `max_rows` default 1000 (max 10k), response ≤ 4 MB (truncated flag).
- `cacheTtlMs` option → Cachex keyed by `sha256(connector, env, op, payload)` per node. Max TTL 5 min; read-only ops only.
- As built (Milestone B, review b-b55): the cache holds at most 2000 entries and skips results above 256 KiB. A Postgres pool queue drop or client timeout counts as a connect failure only when the pool has had no answer for 10 s (else `rate_limited` / `deadline_exceeded`, breaker untouched). Redis `LRANGE`/`ZRANGE`/`ZRANGEBYSCORE`/`SMEMBERS`/`HGETALL` that could return more than `max_rows` elements first ask the count and fail above it; every SCAN `COUNT` is checked. A reconfigure with `url` replaces the stored settings.

| Kind | Driver | Read-only enforcement | Timeouts | Notes |
|---|---|---|---|---|
| postgres (AlloyDB, Supabase, Neon) | `postgrex` | on connect: `SET default_transaction_read_only = on` (read_only mode) + each query in `BEGIN READ ONLY` | `statement_timeout` session setting = min(deadline, setting) | TLS `verify_full` default for public hosts. Prepared statements off (`prepare: :unnamed`) for PgBouncer compatibility |
| mysql / MariaDB | `myxql` | `SET SESSION TRANSACTION READ ONLY` | `max_execution_time` (MySQL) / `max_statement_time` (MariaDB) | |
| redis / valkey | `redix` (`Redix` connections ×pool) | command allowlist per mode. Read: GET MGET HGET HGETALL HMGET EXISTS TTL PTTL TYPE SMEMBERS SISMEMBER SCARD ZSCORE ZRANGE ZRANGEBYSCORE ZCARD LRANGE LLEN STRLEN SCAN(COUNT ≤ 1000). Write adds SET DEL INCRBY HSET HDEL EXPIRE ZADD SADD SREM LPUSH RPUSH. Never: EVAL*, FUNCTION, CONFIG, FLUSH*, KEYS, MONITOR, SUBSCRIBE, CLIENT, DEBUG, MODULE | socket timeout = remaining deadline | TLS + ACL user recommended |
| mongodb | `mongodb_driver` 1.6.x | read_only: only find, findOne, countDocuments, aggregate (rejects `$out`, `$merge`) | `maxTimeMS` | single maintainer risk (Risks) |
| sqlite / Turso | Finch → `POST <url>/v2/pipeline` | read_only: require a Turso read-only token (documented) + reject statements not starting with SELECT/WITH/EXPLAIN (best effort) | HTTP timeout | local `file:` connectors only behind `KET_CONNECTORS_ALLOW_LOCAL_FILES` (off by default: in Docker the path rarely exists, and it would let a typo open Ket's own files) |
| clickhouse | `ch` | `readonly=1` setting per query | `max_execution_time` | customer's own CH, not Ket's |
| http | Finch via `Ket.Egress` | read_only = GET/HEAD only | request timeout | base URL + secret headers. Path must stay under base URL (no `..`, no absolute URLs) |

Later (not designed here): MSSQL (`tds`), DynamoDB, Firestore, Elasticsearch/OpenSearch, Snowflake/BigQuery (read). **R-42:** Snowflake and BigQuery read drivers come with ELT sources (23 §6.5).

### 12.3 Network egress for connectors

- Hostnames are resolved by `Ket.Egress` with the same address guard as `net.fetch` (§5.5).
- Private ranges are allowed by default (`private_network = true`, OD-29), because the customer's DBs are usually on the same private network as Ket. A project admin can turn it off per connector and env.
- Loopback and metadata IPs are always blocked (a connector pointed at Ket's own host is a misconfiguration, never intended).

### 12.4 Credentials

- Stored in `credentials_enc` (Vault) and never returned by the API (the field is write-only; `fingerprint` shown).
- `connectors.test` Op: connect + `SELECT 1` / `PING` / `{ping:1}`. Records status. Its latency is shown in the UI.
- Docs recommend a dedicated read-only DB user for every connector.
- **As built (Milestone B, #53).** `connector_env_configs.credentials_enc` + `kid` hold a `Ket.Vault` envelope of the credentials JSON (AAD `cnn:<connector>:<env>`, so an envelope copied to another row does not open); `Ket.Connectors.credentials/1` opens it. Storing credentials without a keyring is `unavailable`, a config without credentials needs none. The old plaintext column stays readable as `legacy_credentials` for rows written before the vault; the `vault.rewrap` job seals and clears them (`Ket.Connectors.Jobs.Rewrap`, daily 04:43 UTC after the secrets job, also queued by Op `vault.rewrap`, which now returns `connectors_job_id` too) and re-wraps envelopes on an old keyring key (compare-and-set on the kid). `vault.status` counts connector envelopes in `kids` and adds `unsealed` (plaintext rows left; also part of `rewrap_pending`). Secret refs: any credential string may hold `https://ket-secret.invalid/<name>` (the `secrets.ref` URL), replaced at pool start by that environment's current value of the project secret (read past the 60 s cache); unknown → `not_found` (reason `secret`), also in `connectors.test`. A pool whose credentials hold refs subscribes to `ket:secrets` and on a change of its project leaves the registry and drains, so the next call starts a pool with the rotated value while calls in flight finish. Redaction: the plaintexts a pool was started with (ref values under the secret's name, literal values as `<connector>.<key>`; usernames excluded) stay in the pool process's state (never the registry entry), are masked out of connect and test errors (`[secret:<label>]`), and `appdb.query` hands them to the invocation's scrub list before each call that reaches the connector (`Ket.Connectors.query/5` option `on_secrets`). shortcut: the `http` and remote `sqlite` drivers keep their cfg (credentials included) as the pool handle in the registry's ETS entry; move it into the pool process if that matters.

### 12.5 Grant model

- Script `capabilities({connectors: {main: "read"}})` → granted on deploy.
- A `write` grant requires both (a) the connector's `mode = 'read_write'` in that env and (b) `scripts:grant` approval. This is what keeps a staging script's write grant from mattering in production: production's connector config can stay `read_only`.
- App API parity (R-3): the same queries run through Op `connectors.query` with a secret key, under the same mode, caps and audit. For MCP and the agent it is off by default, per-project opt-in, read-only (OD-70, 07).

**As built (Milestone B, #55)**: `Ket.Connectors` (pools, breaker, cache, egress), drivers `Ket.Connectors.Postgres` and `Ket.Connectors.Redis` behind `Ket.Connectors.Driver` (#56 adds a module per kind; until then those kinds are stored but `unavailable`). Decisions the plan left open:
- `credentials` is a JSON column (no `credentials_enc`/`kid`) until `Ket.Vault` exists, like the other stored secrets (#53 moved it to `credentials_enc`, §12.4); configs carry `fingerprint`, `version` (pool key, bumped on every change instead of a separate `cred_version`) and `last_latency_ms`.
- Ops: `connectors.create/list/get/update/delete` (project), `connectors.configure` (PUT, upsert; `url` alternative to settings + credentials; `confirm: :production`), `connectors.unconfigure`, `connectors.test` (`risk: :read`, `confirm: :always`), `connectors.query`, and `connector_settings.get/update` (the OD-70 opt-in `model_queries`; update is `connectors:admin`, REST only). `connectors.query` uses `connectors:read`; write access also needs `connectors:write` (no `connectors:query` special). It is `risk: :read` (no app-DB transaction around the customer DB call) and writes its own audit entry (connector, kind_op, access, outcome, payload sha256).
- Bridge grants: `appdb:<name>:read|write` or project-wide `connectors:read|write` in the invocation's capabilities; a write grant writes only where that env's config is `read_write`, else reads.
- Reads always run read-only (Postgres: `SET TRANSACTION READ ONLY` and rollback, even on a `read_write` config). Postgres params are cast by the inferred placeholder type (uuid, timestamps, numeric, bytea `{"$base64"}`); results map uuid to text, numeric to strings, non-UTF-8 binaries to `{"$base64"}`. Redis `kind_op`s are the `RedisClient` helpers plus `command` and `pipeline` (≤ 100).
- Circuit breaker counts connection-level failures (connect errors, dropped connections) per node; opening marks the config `failing` and sends webhook `connector.failing`, the next success `connector.recovered`. TLS default: `verify_full` for public addresses, off for private ones. `config :ket, Ket.Connectors, allow_hosts:` exempts exact hosts from the guard.
- Not met here: "tests against containers" (Milestone B ruling): Postgres runs against the dev-deps Postgres in a throwaway database, Redis against an Elixir RESP fake (`test/support/fake_redis.ex`); TLS handshakes are not exercised.

**As built (Milestone B, #56)**: one `Ket.Connectors.Driver` module per remaining kind; every kind of the schema now has a driver. Decisions the plan left open:
- `mysql` (`Ket.Connectors.MySQL`, MyXQL): `flavor` setting (`mysql` | `mariadb`, `mariadb://` URLs) picks `max_execution_time` (ms) or `max_statement_time` (s), set per call; reads run in `START TRANSACTION READ ONLY` + rollback (a `read_only` config also sets `SET SESSION TRANSACTION READ ONLY` on connect); SELECT / WITH stream through a server-side cursor. Result adds `lastInsertId`.
- `mongodb` (`Ket.Connectors.MongoDB`, `mongodb_driver` 1.6.4): `type: :single` only (replica-set discovery would connect to hosts the egress guard never saw); commands are built by Ket (`Mongo.issue_command`), reads as one `singleBatch` (or a closing `$limit` stage) of at most `max_rows`. Methods beyond the plan's list: `estimatedDocumentCount`, `distinct`, `insertMany`, `updateMany`, `replaceOne`, `deleteMany`; `$out` / `$merge` aggregations are writes. Extended JSON in, plain JSON out (ObjectIds as hex strings).
- `sqlite` (`Ket.Connectors.SQLite`): Hrana v2 `POST <url>/v2/pipeline` through `Ket.Egress` (no Finch pool: one connection per call, like `net.fetch`), `auth_token` credential; local files via `EctoLibSql` with `PRAGMA query_only` per read, never created when missing. `KET_CONNECTORS_ALLOW_LOCAL_FILES` is a `Ket.Config` boot flag.
- `clickhouse` (`Ket.Connectors.ClickHouse`, `ch`): `readonly=1` sent after `max_execution_time` (whole seconds); reads streamed as `JSONCompactEachRowWithNamesAndTypes` and cut at `max_rows` / 4 MiB by closing the connection (not `max_result_rows`, which also limits subqueries); values are ClickHouse's JSON (whether 64-bit integers are quoted is the server's `output_format_json_quote_64bit_integers`).
- `http` (`Ket.Connectors.HTTP`): settings `base_url`, `headers`, `health_path`; credentials `headers` (object), `bearer_token` or basic auth; reply `{status, headers, body, truncated}` (the runtime adds `json()` / `text()`); `Ket.Egress.request/5` grew `transport_opts` for `tls.ca_pem`.
- Not met here (Milestone B ruling): MySQL and MongoDB run against Elixir wire fakes (`test/support/fake_mysql.ex`, `fake_mongo.ex`: no SCRAM, no TLS), Turso and HTTP against local Bandit servers, ClickHouse against the dev-deps ClickHouse, SQLite against a temp file.

Open questions — none. Resolved: private networks allowed by default for connectors (OD-29).

Risks
- Event-triggered hooks can turn ingest volume into customer-DB load (e.g. 5k events/s × 1 query). Mitigations: `max_concurrency` + `connector_busy`, `cacheTtlMs`, the `when` prefilter, and a dashboard warning showing the projected QPS from the event rate at deploy time.
- `mongodb_driver` has one active maintainer. Fallback: an HTTP connector to MongoDB Atlas Data API-like gateways, or drop Mongo to "later".

---

## 13. "Or via Elixir and loaded dynamically": Elixir hooks

**Decision (OD-08, R-1): admins write Elixir hook modules, Ket compiles them on the server and loads them into the running BEAM. No sandbox: all code is trusted. Elixir hooks use the same hook catalog, versions, deployments, canary, rollback and observability as JS.**

Why this is acceptable: every author is a trusted admin of a single-owner install (R-1). What still matters is that a buggy module cannot take the node down and that staging and production can run different versions; both are handled below.

```elixir
defmodule Ket.Hooks do
  @moduledoc "Behaviour for Elixir hook modules. `use Ket.Hooks` in the script's entry module `Hooks`."
  @type ctx :: map()            # same JSON-shaped ctx snapshot the JS hooks receive (string keys)
  @type effect :: %{required(String.t()) => term()}   # same wire effects as JS: %{"t" => "crash.set_priority", "v" => 5}
  @callback hooks() :: [{hook_id :: String.t(), opts :: keyword()}]          # same ids (incl. ".background") and options as JS
  @callback handle(hook_id :: String.t(), ctx(), Ket.Hooks.API.t()) ::
              {:ok, result :: term(), [effect()]} | {:error, term()}
  @callback ext_functions() :: [{name :: String.t(), (map() -> {:ok, term()} | {:error, term()})}]   # exposed to JS as utils.ext.<name>
  @optional_callbacks ext_functions: 0
end
```

- **Authoring**: a script with `runtime='elixir'` is one or more `.ex` source files with an entry module `Hooks`, created through the same Op `script_versions.create` from the dashboard (Monaco, Elixir syntax mode), the agent or `ket scripts push`. Allowed dependencies: the modules in the Ket release (`Ket.Hooks.API`, Elixir/OTP stdlib, `Jason`, `Finch`); there is no Hex install.
- **Build** (`Ket.Scripts.Build.Elixir`, replaces §9.2 steps 2–7):
  1. Wrap the source in a per-version namespace: `defmodule KetHooks.V<scv hex> do <source> end`. The script's modules become `KetHooks.V<hex>.Hooks`, `KetHooks.V<hex>.Helpers`, and references between them resolve inside the wrapper **[verify alias resolution for multi-segment nested names in the build test]**. This is what lets stable and canary, or staging and production, run different versions at once.
  2. `Code.with_diagnostics(fn -> Code.compile_string(wrapped, "<slug>.ex") end)` in a Task with a 10 s timeout and `max_heap_size` 512 MB. Diagnostics are stored like tsc output; any error → `failed`.
  3. Store the `[{module, beam}]` list as one archive in `Ket.Storage` (`bundle_sha256`), set `elixir_module`, and read the manifest from `Hooks.hooks/0` (each id checked against `HookCatalog`). Then purge the modules on the build node.
- **Loading**: on deploy (and at boot, for every active or paused deployment) each node fetches the archive and calls `:code.load_binary/3` for every module. Elixir hooks run on whichever node dispatches the hook (a sync AI hook runs on the AI node), so every node loads them. A version's modules are purged (`:code.purge` + `:code.delete`) 10 min after its last deployment ends and no invocation of it is in flight.
- **Execution**:
  - In `Task.Supervisor.async_nolink` under `Ket.Scripts.Elixir.TaskSup`, with `Process.flag(:max_heap_size, %{size: 8_000_000, kill: true})` (≈ 64 MB) and the hook deadline via `Task.yield/2` + `Task.shutdown(:brutal_kill)`. These limits are for bugs (an accidental infinite list), not containment.
  - Same variants, fail modes, effects validation and observability rows (`runtime = 'elixir'`).
  - `Ket.Hooks.API` offers the same operations as the bridge (KV, events, connectors, …) as direct function calls, bound to the invocation's env, with the same per-invocation limits. Declared capabilities are shown in the deploy diff, but the BEAM cannot enforce them; the module could call any Ket function. That is accepted under R-1 and stated in the docs.
- **Compiled plugins** with NIFs or Hex dependencies cannot be built from source on the server. They go in `KET_PLUGINS_DIR` as compiled OTP apps (same OTP/Elixir as the release, checked via the `.app` `ket_plugin_api` key), load at boot with `:code.add_patha` + `Application.load`, implement the same `Ket.Hooks` behaviour, and are reloaded by Op `plugins.reload` (org owner, audited). They run one version at a time, so they deploy on the `stable` track only.
- **Use cases**: on-prem integrations (LDAP, internal services), logic that wants in-BEAM speed (R13: 20 µs invoke), custom `utils.ext.*` functions for JS scripts, email providers (`messaging.provider.send:<slug>`, which may call a Swoosh adapter or Finch directly) and custom journey nodes (`journeys.node:<slug>`) (R-28). Their definitions go in the `hooks/0` options (`provider: %{label, config_schema}`, `node: %{name, icon, input, outputs, output, execution}`), and `handle/3` returns the same result maps as JS (`%{"status" => "sent", ...}`, `%{"port" => "hot", "data" => %{...}}`).
- **Testing**: `scripts.test` runs Elixir hooks in a Task with a dry-run `Ket.Hooks.API` (writes captured as `would_do`). `ket dev` runs JS only.
- **As built (Milestone B, #60)**: `Ket.Scripts.ElixirHooks`. Until the scripts tables of #52 exist, Elixir versions live in their own table `elixir_hook_versions` (`scv_` ids, slug, number, status, `elixir_module`, `bundle_sha256`, manifest, diagnostics, a `loaded` flag) with the Ops `elixir_hooks.create|list|get|load|unload|delete|test` and `plugins.list|reload`, all `instance:admin` (org owner/admin only: ADR-46 "operator-only"; never a script, API key or project admin). Decisions the section leaves open:
  - Namespacing is an AST rewrite, not a textual wrapper: every top-level `defmodule X…` and every alias whose first segment is such an `X` becomes `KetHooks.V<16 hex of sha256(scv id)>.X…`, so references between files resolve in any order (multi-segment and nested names tested). Files compile sorted by name with `hooks.ex` last; a top-level name may not shadow `Ket`, `KetWeb`, `KetHooks`, `Elixir`, `Kernel` or any loaded module.
  - Hook options checked at build: `priority timeout_ms durable fail_mode sample decide ttl_ms auth when cors rate_limit`; `capabilities/0` (optional callback) lists the requested capabilities. `when` is not compiled to a prefilter until #52 compiles KEX for both runtimes.
  - The version key of an Elixir version is its `scv_` id, of a plugin `plugin:<app>`. A handler target with `runtime: :elixir` runs in-process; the workerd pool's load shedding does not apply to it. Unload drops the version from the node at once (or after `delay_ms`), then soft-purges its modules until no process runs them, hard-purging after 15 min. `load` is synchronous on the answering node; other nodes fetch and sha-check the archive on the PubSub message; nodes load every `loaded` version at boot.
  - The dry run (`elixir_hooks.test`) treats ops whose capability is a `:write` one, and `net.fetch`, as writes; Ket functions called directly are not intercepted.
  - `utils.ext.<name>` (`ext.call`) looks in the env's deployed Elixir versions, then in plugins (by app name).
  - Plugin `.app` env: `ket_plugin_api: 1` (required), `ket_hooks: Module` (optional; else the first module declaring the behaviour). `KET_PLUGINS_ENABLED=false` disables versions and plugins alike.
  - Deployments (review fix): a script with `runtime='elixir'` takes versions through `script_versions.create` with `.ex` `files` (built synchronously into a `script_versions` row: `elixir_module`, the archive's `bundle_sha256`, `script_hooks` rows) or `plugin: "<app>"` (a loaded plugin, version key `plugin:<app>`, stable track only). The stored manifest is the JS one: hook options renamed (`timeout_ms` to `timeoutMs`, `fail_mode` to `onError`, `ttl_ms` to `ttlMs`, `rate_limit` `{per_second, burst, by}` to `rateLimit`, `cors.max_age` to `maxAge`) and checked by `Ket.Scripts.Manifest` (also at every Elixir build), and `capabilities/0` is either the JS capability map or a permission list mapped onto it. Such versions deploy, canary, roll back and quarantine through the JS Ops; their registry target carries `runtime: :elixir`, and a node loads the stored archive on the version's first dispatch there (shortcut: it stays loaded until restart). Elixir handlers get the JSON-shaped string-keyed ctx with `config`, the dispatcher's invocation id, and the same secret scrubbing of logs, error and `would_do` as JS. `schedules.cron` handlers need a schedule declaration Elixir has no callback for yet, so they are skipped. Pushed (git) Elixir scripts still fail their build.
  - The dry run grants read levels only (every write grant becomes the read grant of the same resource), so `appdb.query` cannot write; temporary loads are reference-counted and left alone once a regular load or unload of the version happens. A plugin directory without `ket_plugin_api` is a library (`status: "library"`): its code path is added, without hook checks.

Options not taken: Lua via Luerl (a second language for no gain once authors are trusted) and a sandboxed BEAM (not possible).

Open questions — none. Resolved: Elixir hooks are trusted admin modules loaded dynamically, no sandbox (OD-08).

Risks
- A buggy Elixir hook can still slow a node (a busy loop inside the heap limit until the deadline kill, or a call into a slow Ket function). It is the owner's own code; heap and time limits catch the common mistakes, and quarantine (§3.4) pauses a version that keeps timing out.
- Each version adds its module atoms to the atom table (never reclaimed). At ~50 atoms per version, 10k versions use 0.05 % of the default 1M table; a gauge `ket_scripts_elixir_atoms` warns at 50 %.

---

## 14. Observability, test harness, replay

### 14.1 ClickHouse tables (`priv/ch/migrations/00NN_scripts.sql`)

```sql
CREATE TABLE ket.script_invocations
(
  env_id        UUID,
  ts            DateTime64(3, 'UTC'),
  inv_id        UUID,
  script_id     UUID,
  version_id    UUID,
  deployment_id Nullable(UUID),
  hook          LowCardinality(String),
  hook_class    Enum8('sync' = 1, 'background' = 2, 'durable' = 3),
  runtime       Enum8('js' = 1, 'elixir' = 2, 'external' = 3),   -- external: 12 §5.3 (also column external_ref String)
  trigger_id    String,                          -- evt_/air_/crs_/fbk_/job_/whk_ id or ''
  user_id       Nullable(UUID),
  status        Enum8('ok' = 1, 'error' = 2, 'timeout' = 3, 'rejected' = 4, 'shed' = 5,
                      'circuit_open' = 6, 'killed' = 7, 'filtered' = 8, 'effect_rejected' = 9),
  error_name    LowCardinality(String),
  error_message String,                          -- ≤ 1 KB, secrets scrubbed
  error_frame   String,                          -- top frame after source-map resolution
  wall_us       UInt32,
  queue_us      UInt32,
  cpu_us        Nullable(UInt32),
  bridge_calls  UInt16,
  bridge_us     UInt32,
  effects       UInt16,
  attempt       UInt8,
  cold          Bool,
  node          LowCardinality(String),
  proc          UInt8,
  log_lines     UInt16,
  ctx_ref       String,                          -- object key of captured ctx snapshot or ''
  request_id    String
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, script_id, hook, ts)
TTL toDateTime(ts) + INTERVAL 30 DAY;

CREATE TABLE ket.script_logs
(
  env_id      UUID,
  ts          DateTime64(3, 'UTC'),
  inv_id      UUID,
  script_id   UUID,
  version_id  UUID,
  seq         UInt16,
  level       Enum8('debug' = 1, 'info' = 2, 'warn' = 3, 'error' = 4),
  message     String,                            -- ≤ 4 KB per line
  attrs       String                             -- JSON
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (env_id, script_id, ts, inv_id, seq)
TTL toDateTime(ts) + INTERVAL 7 DAY;
```

Both are written through the standard batchers (01 §6.3), never synchronously. `filtered` rows (prefilter false) are aggregated per minute, not stored per invocation: `script_invocations` stores one row with `trigger_id=''` and the count in `effects`. **shortcut: the count lives in `effects` to avoid a column; add `filtered_count` if the UI needs more.**

### 14.2 Metrics, traces, tail

- Telemetry: `[:ket, :scripts, :invoke, :start|:stop|:exception]` with metadata `{env, hook, class, status, cold}`, plus `[:ket, :scripts, :bridge, …]`, `[:ket, :scripts, :runtime, :kill]` and `[:ket, :scripts, :build, …]`.
- Prometheus metrics:
  - `ket_scripts_invocations_total{class,status}`
  - `ket_scripts_invoke_duration_seconds` (histogram)
  - `ket_scripts_bridge_duration_seconds{op}`
  - `ket_scripts_shed_total`
  - `ket_scripts_proc_restarts_total`
  - `ket_scripts_isolates_loaded`
  - `ket_scripts_queue_depth`
  - `ket_connectors_query_duration_seconds{kind}`
  - `ket_connectors_busy_total`
- **Traces (v1)**: the shim records a span per bridge call `{op, start_offset_us, dur_us, status}` and returns it in the response. Elixir attaches the spans to the caller's OTel span when `KET_TELEMETRY_OTLP_ENDPOINT` is set, and stores the span summary in `script_logs` (`level=debug`, `attrs.spans`) for the dashboard waterfall. workerd's own `tracing.otlp` stays off by default (no retries, drop on full queue); operators may enable it for deep debugging.
- **Request traces (R-31, 13 §15)**: when the invocation runs on a public request, its resolve/isolate/invoke/result/validate phases and the shim's bridge spans (connector checkout, query, decode) become spans of that request's trace, `script_invocations.request_id` records the request, and the requested `utils.trace` addition (13 §23) lets scripts add their own spans. `.background` and durable invocations link to the request instead (13 §15.4).
- **Live tail**: PubSub `tail:<env_id>:scripts`, sampled to ≤ 200 msgs/s per viewer. Dashboard and `ket scripts logs --follow` read it via `/socket`.
- **Script errors** are source-mapped in Elixir (stored source map; same parser as crash symbolication) before storage. Optional: also report script errors as crashes in a system project (`$script_error`).

### 14.3 ctx capture (for replay)

- Captured ctx snapshots (the exact invoke body minus config) go to `Ket.Storage` kind `script-ctx` (7-day lifecycle).
- Always captured on `error`, `timeout` and `killed`, in every env. `ok` invocations are captured at 1 % in non-production envs and not at all in production (OD-30; env setting `scripts.capture_ok_rate`, default 0.01 / 0).
- PII-tagged props are masked unless the script has `pii` granted; members without `pii:read` see them masked in the replay UI (OD-26).
- DSR deletion deletes snapshots for the user (cross-dep compliance).

### 14.4 Test harness and replay

Added (R-37, 18): entry points of unsaved code (`scripts.entry_points`), per-kind test inputs from catalog test fields, `from.entity`, saved test cases as repo files and the Test panel are specified in 18 §3–§10, which wins over this section.

- **Op `scripts.test`** (sandbox pool, `dry_run` token flag) takes `{version_id | source, hook_id, fixture | from: {event_id | inv_id | air_id | crs_id}, bridge: "mock" | "live_read"}`.
  - `mock`: the bridge answers from fixture mocks (`kv`, `connectors`, `fetch`), declared in the request.
  - `live_read`: reads hit real data (KV, connectors in read-only mode, `config`). Every write op returns success without side effects and is recorded as a "would-do" effect: `kv.set → {key, from, to}`, `net.fetch → {method, url (secrets masked), body preview}`, `events.trigger → {name, props}`.
- **Replay `from: {event_id}`**: rebuild the ctx from CH (`events` row + profile as of now + KV as of now). Approximate, but the profile time-travel is documented.
- **Replay `from: {inv_id}`**: use the captured ctx snapshot (exact).
- Output: `{result, effects, would_do[], logs, spans, status, wall_us}`. The dashboard renders a diff against what the deployed version did for that invocation (if captured).
- The agent's workflow (cross-dep agent plan): write → `script_versions.create` → `scripts.test` (fixture) → `scripts.test from:{event_id}` → `scripts.deploy` (canary, confirm-gated).

Open questions — none. Resolved: ctx capture is 1 % in non-production, off in production, failures always (OD-30).

**As built (Milestone B, #57).**
- Tables: CH migration `0057_scripts.sql` (both tables `sql_exposed: false`; `script_invocations` falls under DSR row deletion by `user_id`, `script_logs` has no user column and a 7-day TTL). `Ket.Scripts.Observe.Writer` (child of `Ket.Scripts.Dispatch` on `scripts` nodes) is an in-memory batcher, not WAL-backed: RowBinary every 1 s or 10k rows, a failed insert keeps its rows (≤ 100k per table, then the oldest drop, `[:ket, :scripts, :observe, :dropped]`). The dispatch status `invalid_result` is stored as `error` with `error_name = InvalidResult`; rejected/shed/circuit_open rows have no ctx. `error_frame` is the top `at …` line as printed (source-map resolution waits for stored maps, #52, and the symbolicator, #87). `cold` comes from the host (first invoke of a version in that process), `proc` from the pool slot; `queue_us` stays 0.
- Redaction: error messages, log lines and attrs are scrubbed of secret-looking values (Bearer/Basic credentials, `password=`/`token:`-style pairs, JWTs, Ket keys, common vendor tokens) before storage and tail; secret refs stay. PII: captures are masked with the project's PII-tagged property keys unless the deployment holds `pii`; `script_invocations.get`, `script_logs.query` and `scripts.test` mask again for callers without `pii:read`.
- Traces: the shim records `{op, start_offset_us, dur_us, status}` per bridge op (≤ 256, `spans` in the invoke response and in `invocation.complete`); stored as one `debug` line `bridge spans` with `attrs.spans`, and emitted as OTel child spans of the caller's current span when there is one. Late logs/errors (`invocation.complete`, `log.flush`) are stored from seq 256.
- Tail: invocation rows on stream `invocations`, log lines on stream `scripts` (`Ket.Ingest.Tail`); read through `events.tail` / its SSE endpoint with `stream=invocations|scripts`, which also needs `scripts:read`, is capped at 200 rows/s per connection, and filters by hook through `event`.
- Capture: also on `effect_rejected` and `invalid_result`. Rate setting: Ops `script_settings.get` / `script_settings.update` (`environments.settings.scripts.capture_ok_rate`), cached per scripts node for 30 s. Snapshot (`script-ctx` JSON): `ctx`, hook, version key, capabilities, ids and `output {status, result, effects, error}`. Lifecycle: `Ket.Scripts.Jobs.PruneCaptures` (daily 03:23) deletes snapshots captured 7–10 days ago; reads refuse older ones. DSR: `Ket.Scripts.Observe.forget_user/2` (the DSR pipeline calls it when it lands).
- Ops (one-dot grammar): `script_invocations.list`, `script_invocations.get` (row, logs, spans, capture), `script_logs.query` (level, substring, inv), `scripts.test`. `scripts.test` also accepts `version_id`, `script`/`canary` (the deployed handler), `deadline_ms`; mocks are `kv`, `connectors`, `fetch` (url prefix), `ops` (any read op); output adds `original` and `matches {status, result, effects, reproduced}` for an `inv_id` replay. `source` answers `unavailable` until the build pipeline (#52); `from: {air_id | crs_id}` and the Elixir dry-run Task (#60) are not built.
- Review fixes (Milestone B): a `scripts.test` invocation gets read-only access to every connector whatever its grant, and `ext.call` is a would-do in both modes (answering `mocks.ops["ext.call"]` or `{}`). Would-do and late (`invocation.complete`) messages go to the process that invokes, on the scripts node, so a forwarded test keeps them; late lines joining before the response are in `logs`, later ones are dropped. Captures and `scripts.test` `result` / `effects` / `would_do` / logs are scrubbed with `Ket.Scripts.Bridge.scrub/2`. Writer: after a failed insert only the timer retries; captures are stored by at most 8 tasks, at most 600 per env and minute (`max_captures_per_min`), and are shed first when the mailbox is over a tenth of `max_queue`. Spans are stored 64 per `bridge spans` line; attrs over 16 KiB become `{"truncated": <prefix>}`. Elixir hook rows carry `runtime = 'elixir'` and the bridge's inv id. `script_invocations.get` serves no capture older than 7 days.
- Secrets (review B): `secrets.get` never reaches the vault in a test, `live_read` included; it answers from `mocks.secrets` (name => value), else `unavailable`. Capture `output` and the `scripts.test` `result`/`effects` are scrubbed of every secret value the bridge gave the invocation.

Risks
- `live_read` replay against customer DBs puts load on them. Same pools and `max_concurrency` apply, and the sandbox pool is limited to 1 process.

---

## 15. Local development CLI (`@ket/cli`, `ket`)

### 15.1 Commands

| Command | What |
|---|---|
| `ket login` | OAuth device flow → `ket_pat_` stored in OS keychain |
| `ket init` | scaffold `ket/` (`ket.config.ts` with project/env ids, `scripts/*.ts`, `tsconfig.json` extending `@ket/script-types/tsconfig`) |
| `ket types` | GET `/api/v1/projects/:prj/script-types?env=` (Op `scripts.types.generate`) → `.ket/env.d.ts` (§7). Re-run automatically by `ket dev` on `cfg:` changes |
| `ket dev [--remote|--local] [--inspect] [--shadow]` | local workerd + host + bridge emulator, esbuild watch, hot reload |
| `ket scripts test [pattern]` | runs `*.test.ts` in local workerd with `@ket/script-test` |
| `ket scripts push [--message] [--update-deps]` | upload source + `package.json` (JS or Elixir) → server builds (§9.2) → prints `scv_`, pinned deps and diagnostics |
| `ket scripts deploy <script> --env <slug> [--version] [--canary <pct>] [--wait]` | Op `scripts.deploy`. `--wait` blocks until ready/healthy. Works with `ket_sat_` in CI |
| `ket scripts rollback <script> --env <slug> [--to <version>]` | Op `scripts.rollback` |
| `ket scripts logs <script> --env <slug> [--follow] [--status error]` | tail / query |
| `ket scripts replay <inv_…|evt_…> [--local]` | replay against the deployed version, or the local working copy |
| `ket scripts dead-letters [--retry <job_…>]` | DLQ |

### 15.2 `ket dev` internals

- The runtime is the npm `workerd` binary at the **same version** as the server (the CLI reads `GET /api/v1/runtime` → `{workerd_version, compat_date, api_versions}` and warns on mismatch). The host worker comes from `@ket/runtime-host`, the same build as `runtime/host`. The capnp config uses TCP localhost sockets on Windows (UDS is used on macOS/Linux).
- Bridge emulator (Node, in the CLI process):
  - `--local` (default): in-memory KV/computed, fixture connectors from `ket/fixtures/connectors/*.json` or a real local DB URL from `.env.local`, `fetch` passthrough with the same loopback/metadata address guard, secrets from `.env.local`, `smartDecide` returns the first candidate unless `KET_DEV_AI=remote`.
  - `--remote`: bridge ops proxied to `POST /api/v1/environments/:env/scripts/dev-bridge` (Op `scripts.dev_bridge`, permission `scripts:write`). Production envs are **read-only** (writes rejected); dev and staging envs allow writes. Capabilities are checked against the local manifest.
- Triggers: a local HTTP UI at `localhost:8787` lists hooks. "Invoke with fixture" and "invoke with recent real event" (fetched via the API) use the same `scripts.test` shapes.
- `--shadow` (v1): subscribes to `tail:<env_id>:events` (dev/staging only) and invokes the local handler for matching hooks in dry-run mode. It prints effects/would-do and does not apply them.
- `--inspect`: passes `--inspector-addr=127.0.0.1:9229` to workerd; attach Chrome DevTools to debug tenant code with source maps.
- npm imports: the CLI runs the same esm.sh resolver as the server (§9.2) against `KET_ESM_URL`, caches files in `.ket/deps/` and writes `.ket/deps.lock.json`; `ket scripts push` sends the lock, so the server pins the same versions the author tested.
- Hot reload: esbuild watch → new content hash → new loader key. The old isolate is left to the process (dev only; it restarts every 200 reloads).

### 15.3 `@ket/script-test`

```ts nocheck needs @ket/script-test, a test runner and its globals (not in script-types)
import { invoke, mockKv, mockConnector, mockFetch, fixtures } from "@ket/script-test";
test("server crash pages discord", async () => {
  const fetches = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
  const r = await invoke("crash.report", fixtures.crash({ client: "server" }), { secrets: { alertsWebhook: "https://discord.com/api/webhooks/1/x" } });
  expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
  expect(fetches.calls[0].body).toContain("SERVER CRASHED");
});
```

The test runner uses the CLI's workerd and Node's built-in `node:test` (no vitest dependency for users). `expect` is a small built-in. Fixtures are generated from ctx JSON schemas.

**As built (Milestone B, #54).**
- Packages: `@ket/cli` (`ket`, bin `dist/bin.js`; library `@ket/cli` and the local runtime `@ket/cli/local`) and `@ket/script-test`. The local runtime builds a script exactly like `Ket.Scripts.Build` (module map `__ket_main.js` + the vendored `@ket/script-runtime` + esbuild's `script.js`, `nodejs_compat` only for `node:*` imports), runs the committed `runtime/host/host.js` in the npm `workerd` pinned with the server (`WORKERD` overrides) on 127.0.0.1 TCP on every OS, and checks results like dispatch does: the hook's op allowlist and effect set from `hooks.json`, the manifest's capabilities against each bridge op. Local deadlines are the variant's default with a 2 s floor (a cold isolate on a laptop); `deadlineMs` tests the real budget. Floating bridge calls of a sync hook are awaited through `invocation.complete`.
- Bridge emulator (`--local`): User Store with CAS, incr and idempotency keys (a replayed invocation is a no-op), computed, users, flags, `events.trigger` (recorded), `ai.smart_decide` (first candidate; 300 ms default timeout → no decision), `appdb.query` from connector mocks, `config.get` from `ket.config` `dev`, secrets from `.env.local` (every entry, by name; refs substituted in `net.fetch`), `net.fetch` from mocks or the network behind the loopback/link-local/metadata guard; unknown ops answer `unavailable` unless mocked. Dry run (`--shadow`) turns writes into would-do entries. `--remote` sends every op to Op `scripts.dev_bridge` (`POST /api/v1/environments/:env_id/scripts/dev-bridge`, REST only, risk read so no Op transaction wraps bridge writes): a synthetic invocation with the local manifest's grants and the hook's allowlist, production read-only (live-read would-do), `secrets.get`, `batch` and `invocation.complete` refused.
- `GET /api/v1/runtime` is Op `script_runtime.get` at `GET /api/v1/projects/:project_id/scripts/runtime` (Ops are scoped); `ket dev` warns when its workerd differs. The Ops' REST routes the CLI uses are `packages/cli/src/routes.json`, checked against the registry by a server test; the REST layer itself is #106, so the CLI is tested against a fake server.
- `ket login`: RFC 8628 device flow when `/.well-known/oauth-authorization-server` advertises `device_authorization_endpoint`, else a pasted `ket_pat_`/`ket_sat_` token; a token in the CLI's environment wins (CI, see `packages/cli`). shortcut: tokens live in a 0600 `credentials.json` under the user config dir, not the OS keychain. `ket init` scaffolds `ket/` (config, an example script and test, tsconfigs, package.json, `.env.local`). Scripts are `scripts/<slug>.ts` or `scripts/<slug>/index.ts`; `ket scripts push` creates missing scripts, uploads sources (never `*.test.ts`) with `package.json` dependencies and `.ket/deps.lock.json`, and waits for the build; `deploy` without `--version` pushes first, `--version latest` takes the newest ready one, `--canary <pct>` is a canary track; `logs --follow` reads the tail stream `stream=scripts`; `replay --local` runs the captured ctx against the working copy.
- `ket dev` page (127.0.0.1, Host-checked against DNS rebinding; any free port when 8787 is taken or reserved): hooks per script, fixture ctx per hook, "invoke with fixture", "invoke with a recent real invocation" (its captured ctx). Not built: invoking from a stored event (no event read Op yet). `ket dev` runs `ket types` at start and then every `--types-interval` seconds (default 30, `0` off), rewriting `.ket/env.d.ts` only when it changed (shortcut: a poll, no push channel for registry changes). Since #53, `script_types.generate` types `config` from the config vars (key => var type, `| null` without a default or, with `env_id`, a value in that environment).
- `@ket/script-test`: `invoke`, `mockFetch` (`calls`), `mockConnector`, `mockOp`, `mockKv`/`kv`, `fixtures` (one builder per ctx type, `fixtures.for(hook)`), `configure`, `reset`, `expect`; `--import @ket/script-test/globals` installs node:test's functions and `expect`. `ket scripts test` runs each `*.test.ts` in its own Node, told which script it tests (`foo.test.ts` → `foo.ts`). The four §8 examples run as tests there (`packages/script-test/test/owner-examples.test.ts`).

Open questions — none.

Risks
- Windows workerd support exists (01 §8.1), but UDS on Windows is avoided in dev. CI covers macOS/Linux/Windows for `ket dev` smoke tests.

---

## 16. Security and resource limits

Under R-1 this section protects the server, the environments and the logs from **bugs** in trusted code, and the customer's app from its **untrusted end users**. It does not defend against a malicious script author.

| Layer | Control | Protects against |
|---|---|---|
| V8 isolate per version × env | memory separation inside a process; module globals never cross envs | staging state leaking into production |
| Process | `:default` pool (default 1 process, OD-74) + 1 sandbox process for tests, replay, agent drafts and manifest extraction | a broken draft stalling production hooks |
| OS | uid `ket-wd`, read-only root, no capabilities, `no_new_privs`, seccomp default, cwd `/var/empty` | a script (or npm package) writing to Ket's files by accident |
| cgroup v2 (MuonTrap) | `memory.max` 1 GiB, `memory.oom.group`, `cpu.max` 2 cores, `pids.max` 64 (or `nocgroup` + boot warning) | a runaway script starving the node |
| CPU time | no per-isolate CPU limit in OSS workerd. Deadline + watchdog kill + quarantine; `limits.cpuMs` passed anyway (advisory) **[verify S2]** | infinite loops |
| Network | script `globalOutbound` = host Egress → bridge `net.fetch`; host outbound deny-all; no `connect()`; no `disk` services; loopback/link-local/metadata blocked, private ranges allowed (§5.5) | end-user-supplied URLs reaching Ket or the metadata service |
| In-flight registry | per-invocation env, op set, deadline and limits (§5.3); bridge socket 0660 `ket:ket-wd` | stale handles, ops a hook variant must not call, runaway bridge loops |
| Capability grants | manifest + `scripts:grant` approval on escalation | a script touching more than its author meant; unreviewed agent deploys |
| Limits | per-invocation bridge/fetch/connector/byte limits (§5.4), connector `max_concurrency`, shedding order (§6.3), `events.trigger` depth ≤ 3 | one hook flooding the node or a customer DB |
| Size limits | bundle ≤ 10 MB, env ≤ 1 MiB (workerd), ctx ≤ 256 KB, result ≤ 256 KB, logs ≤ 64 KB/inv | memory blow-ups |
| Secrets | refs by default, plaintext only via `secrets.get`; every returned or substituted value scrubbed from logs, errors and captures (§11) | secrets in logs |
| End-user identity | `ctx.user.verified` (Ket user token or server key, 01 §4.7); verified-only per-user state by default (OD-19) | end users spoofing an `appId` from a public key |
| PII | PII-tagged props masked in ctx unless the script has `pii`; masked in the UI without `pii:read` (OD-26) | end-user PII in logs and replays |
| Supply chain | pinned workerd (sha256 checked at image build), esbuild, tsc, script-runtime vendored; npm deps pinned per version with per-file sha256 (§9.2); Trivy on the image | a changed upstream package altering a deployed version |
| Audit | every deploy, rollback, grant, secret reveal and plugin reload; script-actor writes (`flags.set_state`, `users.set_props`) audited as `actor_kind=script, on_behalf_of=<deployer>` | "who changed this" |

Docs statement: script authors and dashboard members are trusted admins (R-1). Scripts and Elixir hooks can do anything Ket's own code can do on that server; the limits above stop accidents, not intent. Protect admin accounts with SSO/2FA; every deploy is audited.

Open questions — none. (Cloud free tier and per-tier pools are moot, R-1, OD-77.)

Risks
- Trusted code means a compromised admin account can run arbitrary code on the server (10-decisions risk). Mitigations: SSO/2FA for admins, the audit log of every deploy, and production deploys confirm-gated for the agent.
- workerd is not a hardened sandbox. That is fine under R-1, but it rules out ever hosting other people's scripts on the same install without a new design.

---

## 17. Performance budgets

Reference node (OD-39): **4 vCPU / 8 GB / NVMe**, `KET_ROLES=all`, 1 node (the headline topology, OD-38), default `KET_WORKERD_PROCS=1`. All rows are at the server, excluding customer network.

How the numbers were re-based from the earlier 8 vCPU / 16 GB / 4-process drafts (all re-based rows are **estimates until the S2/S6 benchmarks run on the reference runner**):
- workerd runs JS on one event-loop thread per process, so invoke throughput scales with **processes**, not vCPUs: ~2.5k trivial inv/s per process (the old 10k at 4 processes). A second process roughly doubles it until the Elixir side (ctx encode, Finch, bridge) saturates, which on 4 vCPU we put near 5k inv/s.
- Elixir-side throughput (bridge, connectors, Elixir hooks) is CPU-bound on the BEAM: halved with the cores.
- Single-request latencies (p50/p99 of one invoke, cold load, restart, build) do not depend on core count at these loads and are unchanged.
- Rows bound by disk (SQLite Oban), network (deploy propagation) or per-core work (dispatch check) keep their numbers.

| # | Path | Throughput | p50 | p99 | Memory | Design lever | Bench (CI) |
|---|---|---|---|---|---|---|---|
| P11 | Warm invoke, trivial hook (incl. Elixir ctx encode + UDS + host + RPC) | 2.5k inv/s per workerd process; 2.5k/node at the default, ≈ 5k/node with 2 processes (est.) | 0.8 ms | 5 ms | ≤ 1 GiB per proc | UDS keep-alive, ctx by value + config by ref, affinity routing | `runtime/bench/invoke` (Elixir driver + real workerd, Benchee) |
| P12 | Cold load (version not loaded) | — | 15 ms | 50 ms | ≤ 8 MB/isolate avg | local disk BundleCache, prewarm on deploy | `runtime/bench/cold` (1 MB bundle, cache primed) |
| P13 | Bridge round trip (ETS-backed op) | 25k calls/s/node (est.; ≈ 12k/s from one workerd process) | 0.2 ms | 1.5 ms | — | Bandit UDS, registry lookup in 2 µs, auto-batching | `runtime/bench/bridge` |
| R1 | Bridge batch of 10 ops | 5k batches/s (est.) | 0.4 ms | 2 ms | — | one round trip | `runtime/bench/bridge --batch 10` |
| R2 | Sync hook in AI path (`initialPickModel`, 1 KV read via prefetch) added to request | 2.5k req/s (est.; = P11 at the default) | 1 ms | 6 ms | — | prefetch → 0 bridge calls | `k6/ai_proxy_mock_hook` |
| R3 | Dispatch check on ingest per event (no subscription) | ≥ 10M checks/s/core | 0.05 µs | — | MapSet in ETS snapshot | membership test only | `bench/scripts_dispatch_check` |
| R4 | Event hooks sustained (trivial handler, sync lanes + `.background`) | 2.5k inv/s/node at the default, ≈ 5k with 2 processes (est.) | 2 ms end-to-end queue→done | 20 ms | queue ≤ 64 MB | bounded Task.Supervisor, per-user lanes, shed on full | `k6/ingest_with_hooks` |
| R5 | Durable via WAL consumer | 2.5k inv/s/node at the default (est.) | — | lag ≤ 2 s | — | no DB row per event | `bench/scripts_wal_consumer` |
| R6 | Durable via Oban (retries/jobs/cron) | PG 1.5k/s (est.; PG shares the 4 cores), SQLite 300/s (fsync-bound, unchanged) | — | pickup ≤ 1 s | — | Oban Basic/Lite | `bench/oban` (P25 subset) |
| R7 | Process kill → replacement ready | — | 120 ms | 300 ms | — | pre-rendered config, MuonTrap | `runtime/bench/restart` (S5) |
| R8 | Deploy/rollback → active on all nodes (3-node cluster) | — | 300 ms | 2 s | — | PubSub + prewarm | `e2e/script_deploy` |
| R9 | Version build (1 MB bundle, esbuild + manifest, deps cached) | — | 400 ms | 1.5 s | ≤ 512 MB transient | esbuild Go binary, content-addressed dep cache | `bench/script_build` |
| R10 | Type-check (TS 7 native, 5k-line script + types) | — | 1.5 s (est.) | 6 s (est.) | ≤ 512 MB | async, advisory; fewer cores for tsc's parallel checker | `bench/script_typecheck` |
| R11 | Connector overhead (Elixir side, PG local, pooled) | 2.5k q/s/node (est.) | 0.3 ms | 2 ms | ≤ 3 conns/pool | lazy pools, prepared off | `bench/connector_pg` with local PG |
| R12 | `net.fetch` overhead vs direct Finch | — | +0.3 ms | +2 ms | ≤ 64 KB buffer/stream | streaming pass-through | `runtime/bench/egress` against local mock |
| R13 | Elixir hook invoke | 25k inv/s (est.) | 20 µs | 100 µs | — | in-BEAM Task | `bench/elixir_hook_invoke` |
| R14 | workerd idle process RSS | — | — | ≤ 60 MB **[verify S2]** | — | — | `e2e/footprint` |
| R15 | Per-loaded isolate memory (1 MB bundle) | — | 4 MB | 10 MB | cap 128/proc | affinity, recycle | S2 + nightly `runtime/bench/isolates` |
| R16 | Dispatch with branch routing (§21.7), per in-scope branch flag | — | +1.5 µs | +5 µs (est.); 0 with no branch flag in scope; selection compile on LRU miss ≤ 50 µs | ≤ 1024 selections per env | route lists precompiled per (script, hook), memoized flag eval | `bench/scripts_dispatch_branch.exs` |
| R17 | Git ref advertisement (`info/refs`, 200 refs) | — | 10 ms | 50 ms (est.) | — | refs from an ETS snapshot of `git_refs` | `bench/git/advertise.exs` |
| R18 | `git push` of one changed script (excl. the R9 build) | — | 100 ms | 300 ms (est.) | ≤ 64 MB per push | stream-indexed pack, objects > 1 MiB spilled to disk, one tx | `bench/git/push.exs` + `git-interop` |
| R19 | `git clone` of a 50-script / 5 MB repo | — | 0.5 s | 2 s (est.) | ≤ 64 MB | no-delta pack: stored deflated objects + headers, zero recompression | `bench/git/clone.exs` |
| R20 | Linked remote: webhook → new commit imported (excl. build) | — | 5 s | 30 s (est.) | — | depth-1 fetch, Oban unique per remote | `e2e/git_remote_sync` against a local Gitea |

Hooks/s per node (summary): ≈ 2.5k trivial invocations/s per workerd process, so 2.5k/s at the default of 1 and ≈ 5k/s with `KET_WORKERD_PROCS=2` on the reference node. Realistic handlers with 2 bridge calls are budgeted at ≈ 1.5k/s per process; plan capacity at 50 % of this. Memory on the 8 GB node: 1 workerd process ≤ 1 GiB + sandbox ≤ 1 GiB, inside the node budget (01 P23 excludes workerd).

Benchmark method:
- `runtime/bench/*` are Benchee suites in `server/bench/` that start a real `Ket.Scripts.Runtime` with the pinned workerd binary and fixture bundles from `bench/fixtures/scripts/` (trivial, kv-2, cpu-1ms, 1 MB bundle). They are part of the PR gate (01 §11.3: median > 10 % regression fails). Each P11/R4 run reports both 1 and 2 processes.
- k6 scenarios (`bench/k6/ai_proxy_mock_hook.js`, `ingest_with_hooks.js`) run nightly on the reference runner (4 vCPU / 8 GB / NVMe) with thresholds mirrored from this table.
- Chaos (nightly): a job deploys `fixtures/scripts/infinite_loop.ts` under load. It asserts the watchdog kill ≤ 1 s, quarantine after 3 kills, no invocations lost beyond that process's in-flight set, and that P11 recovers within 5 s.
- Chaos `hook_sleeps_15min` (v1 gate, nightly): a durable `events.trigger.background` handler sleeps 15 min under P1 load. Asserts ingest p99 unchanged (≤ 10 ms), WAL size bounded by the hook budget (2 GiB), spill to Oban observed, zero batcher lag.
- Chaos `slow_sync_lane` (v1 gate): a sync `events.trigger` handler sleeps 4 s for one user under load. Asserts other users' hooks keep R4 p99 and that user's lane caps at 64 with `shed` recorded.
- Chaos `dup_batch_two_nodes_plus_replay` (v1 gate): the same KPK batch is posted to two edge nodes and one node is killed before checkpoint (WAL replay). Asserts each event uuid invoked its `events.trigger` hook at most once per (user owner, 24 h) window, `userTriggerCount` exact, and owner example 2 leaves `suggestedDiscount = 5`, not 10.
- Topology bench (v1 gate, secondary to the 1-node headline, OD-38): P11/P14/R2 re-run on the 3-pod Helm topology (edge, api, scripts separate; `state` role on edge+scripts) with remote shard owners.
- Soak (weekly): 6 h at 70 % of R4 with 1,000 distinct versions rotating. Gates: workerd RSS bounded by the cap/recycle policy, no `:ket_inflight` leak, BundleCache within its LRU limit.

Open questions — none. Resolved: default 1 workerd process, configurable (OD-74); reference hardware 4 vCPU / 8 GB / NVMe (OD-39).

Risks
- Every number above is pre-spike, and the rows marked (est.) were scaled, not measured. S2 and S6 can move P11, P12, P13, R14 and R15. If they miss, the fallbacks are named in §20.
- At the default of one process the node's whole script capacity is one event loop. An install that outgrows ≈ 2.5k inv/s raises `KET_WORKERD_PROCS`; the dashboard shows process utilisation and suggests it at 70 %.

---

## 18. Ops and permissions owned by this subsystem

| Op | Permission | Confirm | Notes |
|---|---|---|---|
| `scripts.list/get` | `scripts:read` | never | |
| `scripts.create/update/delete` | `scripts:write` | delete: destructive | |
| `script_versions.create/list/get/diff` | `scripts:write` / `scripts:read` | never | create is async (202) |
| `scripts.test` | `scripts:write` | never | sandbox pool (JS) or dry-run Task (Elixir) |
| `scripts.deploy` / `scripts.rollback` / `scripts.promote` / `scripts.pause` / `scripts.resume` | `scripts:deploy` (+ `scripts:grant` on escalation) | `:production` | agent/MCP must confirm |
| `script_deployments.list` **[added, Milestone B]** | `scripts:read` | never | an environment's deployment history, newest first, filters script/status/track |
| `scripts.canary_status` **[added, Milestone B]** | `scripts:read` | never | canary vs stable over the monitor window and the verdict the next check applies (§9.5) |
| `scripts.invocations.list/get`, `scripts.logs.query` | `scripts:read` | never | `pii:read` for unredacted ctx |
| `script_dead_letters.list/retry/discard` | `scripts:deploy` | discard: destructive | named `scripts.dead_letters.*` before the one-dot Op grammar |
| `script_handlers.list`, `script_handlers.stats`, `script_breakers.list` **[added]** | `scripts:read` | never | installed handlers; per-hook counts and p50; breaker states per scripts node |
| `script_handlers.reload`, `script_breakers.reset` **[added]** | `scripts:deploy` | never | re-read the env's registry on every node; close one breaker |
| `script_schedules.list` **[added]** | `scripts:read` | never | cron schedules of the env: cron, tz, enabled, catch-up, next/last run |
| `script_schedules.update`, `script_schedules.run` **[added]** | `scripts:deploy` | never | per-env enable toggle (a resumed schedule skips what it missed); run once now as a durable job |
| `script_types.generate` (named `scripts.types.generate` before the one-dot Op grammar) | `scripts:read` | never | `ket types` |
| `script_runtime.get` **[added, Milestone B]** | `scripts:read` | never | workerd / compat date / API versions for `ket dev` |
| `scripts.dev_bridge` | `scripts:write` | never | prod = read-only |
| `config_vars.*` | `config:write` / `config:read` | `:production` for set_value | |
| `secrets.create/rotate/delete` | `secrets:write` | `:production` | |
| `secrets.reveal` | `secrets:reveal` | always | excluded from agent tools |
| `connectors.create/update/test/delete` | `connectors:write` | update creds: `:production` | |
| `plugins.list/reload` | org `owner` | always | compiled plugins in `KET_PLUGINS_DIR` (§13) |
| `jobs.enqueue` | `scripts:deploy` | never | app-API form of the bridge op (R-3); runs `jobs.run:<name>` of the active deployment |
| `git.refs.list`, `git.log`, `git.trees.get`, `git.blobs.get` | `scripts:read` | never | REST twins of fetch (§21.5) |
| `git.commits.create` (files JSON → commit on a branch, like a contents API) | `scripts:write`; on `env/<env>`: `scripts:deploy` on that env | env branch: `:production` | same pipeline as a push (§21.4) |
| `git.branches.create/delete` | `scripts:write` | delete: destructive | `env/*` branches follow their env and cannot be deleted |
| `git.branches.promote {from, to_env}` | `scripts:deploy` | `:production` | fast-forward onto `env/<to_env>` (§21.4) |
| `git.settings.update` (protected patterns, `max_branches`) | `scripts:admin` | never | |
| `git.remotes.create/update/delete/list/sync_now` | `scripts:deploy` + `secrets:write` for the token | always for agent/MCP (`risk: :egress`) | §21.6 |
| `deploy_requests.list/get` | `scripts:read` | never | §21.4 |
| `deploy_requests.approve/reject` | `scripts:deploy` on the env (+ `scripts:grant` when `cap_diff` is non-empty); interactive, approver ≠ requester | always | needs a member session, never a key or agent token (01 §9.3) |

New permissions for 01 §4.5: `scripts:grant`, `config:read`, `config:write`, `secrets:write`, `connectors:write`.

Every Op here is in the registry (ADR-31), so it is on the secret-key REST API, in OpenAPI and (subject to its confirm rule) in MCP and the agent: scripts can be created, built, tested, deployed and rolled back from the app or CI exactly as from the dashboard (R-3). The bridge ops' app-API equivalents are listed in §5.4.

---

## 19. Cross-dependencies (interfaces this plan needs)

| From | Interface needed |
|---|---|
| **01 Architecture** | Add terms: Capability manifest, Grant, Secret ref, Version affinity, Quarantine, Prefilter. Add hook-id families from §6.1 (`flags.evaluate:<key>` refines `flags.evaluate`). Add CH tables `script_invocations`, `script_logs`. Add env vars `KET_SCRIPTS_MAX_INFLIGHT`, `KET_SCRIPTS_MAX_ISOLATES_PER_PROC`, `KET_SCRIPTS_SANDBOX_PROCS`, `KET_SCRIPTS_ALLOW_HTTP`, `KET_PLUGINS_ENABLED`, `KET_PLUGINS_DIR`, `KET_TSC_BIN`, `KET_ESBUILD_BIN`, `KET_CONNECTORS_ALLOW_LOCAL_FILES`. Add `KET_WORKERD_MODE=nocgroup`. Add permissions (§18). Add spikes S6, S7 (§20). Add storage kind `script-ctx`. Resolve the unix-socket **[verify]** (done, §1). Add PubSub topic `scv:<id>`. |
| **Ingest** | (a) `Ket.Ingest.subscribed?(env_id, name)` fed from the scripts snapshot (MapSet), called after WAL ack. (b) A WAL consumer API with an independent checkpoint, a lag metric and an independent retention budget (`Ket.Ingest.WAL.consumer(:scripts_durable, filter_fun, max_bytes: 2 GiB, max_lag_s: 3600, on_over_budget: :spill)`), running on the edge node that owns the WAL (§10.1). (c) `Ket.Ingest.append_server(env_id, event, opts)` for `events.trigger` / `users.set_props`, accepting a caller-supplied event id and deduping by id ≥ 24 h. (d) Batch hook point for `events.transform` (v1) between WAL and batcher. |
| **Users / Shard / UserKV** | `Ket.Shard.user_snapshot(env_id, user_id, prefetch: [kv: keys, counts: names])` ≤ 2 ms. `Ket.UserKV.get_many/3`, `cas/5` (expect_ver), `incr/4`, `delete/3` returning versions. Per-user event counters for names with hooks, incremented inside `Ket.Shard.dispatch_events/4` together with the per-user recent-uuid dedupe set (§6.3; bootstrap from CH on miss). `cas`/`incr` accept `idem`. Reserved `$`-prefixed keys rejected for script/API writers. Shard ring over the `state` role (01 §7.3). Lifecycle notifications `users.created/identified/merged`. |
| **AI** | Call sites for every `ai.*` hook with remaining deadline. `Ket.AI.Decide.run(request, opts)` (bridge op `ai.smart_decide`) for `smartDecide` (modes pickModel/classify/boolean, cache, own timeout). Apply effects `ai.set_params/ai.tag` (initialPickModel and beforeSend), `ai.set_messages/add_fallback/block` (beforeSend) and `ai.conversation.set_model/set_model_reasoning_effort/set_metadata/clear_overrides` (sticky conversation state); fallback-chain results from initialPickModel. `Ket.AI.Budgets.usage(env, user)` for `ctx.spending`. Model alias snapshot (`ModelRef` fields). Internal completion path for `ai.complete` (v1). |
| **Flags** | A rule type `script` that delegates to `flags.evaluate:<key>` with fail-open to the remaining rules. Per-user overrides read from user-KV namespace `$flags` (and included in local-eval bootstrap). `Ket.Flags.Eval.evaluate/3` for `flags.get`. Op `flags.update` callable by `:script` actor (v1). Expression compiler reusable for `hook({when})` on ctx JSON. |
| **Crashes** | Call sites `crash.report/issueCreated/regressed/beforeGroup`. Effects application (priority 1–5 where 5 = most urgent, tags, assign, ignore, skip_alerts, fingerprint). `fullContent` renderer (≤ 256 KiB). `issue.shortId`, `issue.newInRelease`. Source-map resolver reusable for script stack traces. |
| **Feedback** | Call sites `feedback.submitted`, `feedback.surveyResponse`. Effects `set_category/add_tags/set_sentiment`. |
| **Computed** | `Ket.Computed.put/get/delete(env, key, user?, value, ttl, public?)`. Edge routes `/c/v1/compute/:key` → compute hook and `/c/v1/fn/:script/*` → `http.route` (v1). App reads of user KV use the single route `GET /c/v1/users/:app_user_id/kv?keys=…` (02 §11.2). |
| **Pipelines** | Incoming webhook endpoint `/i/v1/hooks/:whk_id` with verification presets (Stripe, GitHub, HMAC) executed in Elixir, persisting to Oban before 202. `Ket.Egress` (SSRF guard, pinned-IP Finch pools) shared with outbound webhooks. |
| **Cohorts / Analytics** | `cohorts.entered/left` diffs on recompute, `sessions.ended` (v1). |
| **Compliance** | DSR delete purges user KV, `$flags` overrides, ctx snapshots (`script-ctx`), and `script_logs`/`script_invocations` rows for the user (`ALTER TABLE … DELETE` or TTL-based). Calls the `users.deleted` hook. PII tags available to redact ctx. |
| **Ops / Authz / Audit** | `%Ket.Actor{kind: :script, id: dpl_…, on_behalf_of: deployer}`. Ops in §18 registered with `confirm`. Audit rows for script-actor writes. |
| **Agent / MCP** | Tools generated from §18 Ops. MCP resources `ket://script-types` (the `.d.ts` + `hooks.json`), `ket://scripts/<scr>/source`, `ket://scripts/<scr>/versions/<n>/diagnostics`. Agent policy: deploy only after a passing `scripts.test`. Agent runs never get `secrets.reveal`. |
| **UI** | Monaco editor (lazy chunk, TS 6 JS language service in a worker, loads `@ket/script-types` + generated types), diagnostics, capability-diff approval dialog, deployments/canary view, invocations/logs table, live tail, replay diff, dead-letter list. |
| **Docs** | Script API reference generated from `@ket/script-types` + `hooks.json` (hook catalog page with class, timeouts, fail mode); guides for `ket dev`, connectors, secrets, examples (§8); a performance page with §17 numbers. |
| **Usage** | `script_invocations` (count, wall ms) and egress bytes per env from CH rollups, shown on the scripts page (no billing, R-1). |

---

## 20. Spikes and build order

### 20.1 Spikes (week 1–2)

| Id | Question | Pass | Fallback |
|---|---|---|---|
| S2 (extended) | `workerLoader` in OSS workerd: 10k distinct versions; memory per isolate; cold p99; `ctx.exports` loopback with `props`; `tails` delivery and `cpuTime` presence; `limits.cpuMs` enforcement; single-threaded event loop; empty-`allow` network; behaviour under gVisor | cold p99 ≤ 50 ms; ≤ 10 MB/isolate; props work | no props → identity via token only. No cpuTime → cgroup attribution. No eviction (expected) → recycle policy (already designed) |
| S5 | MuonTrap cgroup v2 in Docker/k8s, kill → ready | restart p99 ≤ 300 ms, OOM kills group | k8s sidecar limits; `nocgroup` mode |
| **S6** (new) | Bridge latency: Bandit UDS HTTP/1.1 vs a multiplexed WebSocket, 50k calls/s | P13 met with HTTP | switch to WebSocket framing (host keeps one socket per process) |
| **S7** (new) | Watchdog: a CPU-looping isolate is detected and killed ≤ 1 s, with collateral loss limited to that process's in-flight work | pass | lower `max_inflight`, more processes |

### 20.2 Build order

1. **M1 (weeks 1–3)**: capnp template + `Runtime.Proc`/`Pool`/`Router`/`Watchdog`; host worker; invoke + bridge skeleton (`config.get`, `user.kv.*`, `events.trigger`, `net.fetch`); build pipeline (esbuild, manifest); `script_versions`/deployments DDL; deploy/rollback Ops; `events.trigger:<n>`, `crash.report`; logs + `script_invocations`. Gate: P11/P12/P13 benches green.
2. **M2 (weeks 4–6)**: AI hooks (`initialPickModel`, `beforeSend`, `onResponse`, `conversation.newMessage`), `smartDecide`, `flags.evaluate`, `feedback.submitted`, user lifecycle hooks, secrets + refs, config vars, connectors PG + Redis, capabilities + grants, `ket dev --local`, `ket types`, `@ket/script-test`, `scripts.test` + replay from event, durable via WAL consumer + Oban retries, cron, `jobs.*`, dead letters, quarantine.
3. **M3 (v1)**: canary + auto-rollback, remaining connectors, `events.transform`, `http.route`, `computed.compute`, webhooks-in, `ai.onRequest.onError`, `ai.complete`, traces, ctx-snapshot replay, shadow mode, Elixir plugins, `--inspect`, templates.
4. **Later**: cloud tier pools + gVisor, dedicated pools, messaging hook, Luerl only if demanded.

Open questions — see each section. The ones with the most consequences:
1. Elixir-hooks meaning (§13).
2. Math.max/min and the `createdAt` direction in the examples (§8).
3. The `ctx.spending` scope (§7).
4. newMessage async vs sync (§6).
5. The default process count (§17).

Risks — the main ones:
1. No CPU limits per isolate in OSS workerd (§3.4, §16).
2. No isolate eviction in OSS workerd (§1, R3).
3. Cloud multi-tenancy depends on gVisor (§16).
4. Customer-DB load from event hooks (§12).

---

## 21. Git-backed scripts (R-15, R-18)

### 21.1 Model

Every **project** has one git repository served by Ket over smart HTTP: `git clone https://<host>/<org>/<project>.git`. The app DB stays the single source of truth; git is a protocol view over it ("simulated storage"), so every node can serve it and there is no disk owner. Branches exist everywhere: the editor, the REST API, deploys and flags.

| Ref | Meaning | Who may update it |
|---|---|---|
| `refs/heads/env/<env-slug>` (e.g. `env/production`, `env/staging`) | the environment's script set. One per environment, created and deleted with the env. A push here is a deploy to that env (§21.4) | `scripts:deploy` on that env; fast-forward only; never deleted by a push |
| `refs/heads/main` | default branch (`HEAD`), free; created at repo creation with production's tree | `scripts:write` on the project |
| `refs/heads/<other>` | free branches (features, experiments); built on push, routed to users only by `branch` flags (§21.7) | `scripts:write`; force-push allowed unless the name matches `git_repos.settings.protected` |
| `refs/ket/deployed/<env-slug>` | read-only: the commit live in that env; equals the env branch head except while a deploy request is pending or after one was rejected | Ket only |

**Forge primary (R-32, 14 §7).** A project may instead make a repository on GitHub, GitLab, Bitbucket, Gitea or Forgejo its primary: Ket keeps this same repo and these refs as a follower of the forge (every mapped branch imported through the §21.6 machinery), the branch → env mapping replaces the literal `env/<env>` names when the forge repo uses other names, and every Ket-side write (dashboard, agent, scratchpad promote, `git_commits.create`, deploys) is pushed to the forge first and lands here only when the forge accepted it. Pushes to Ket's own smart-HTTP endpoint are refused in that mode (`ng <ref> primary is <forge url>`).

Branch names follow `git check-ref-format`, ≤ 100 bytes; the `env/` prefix is reserved. In the owner's wording "a script missing in that branch comes from main": here the fallback is the env's own branch, i.e. what is deployed in the env that evaluates the flag. Key grants may narrow pushes by `match.branch` (01 §4.5), e.g. `ci/*`.

### 21.2 Implementation decision

| Option | License vs AGPL-3.0 | Server side (upload-pack / receive-pack) | Storage | Verdict |
|---|---|---|---|---|
| Pure Elixir `Ket.Git`: pkt-line, protocol v2 `ls-refs`/`fetch`, receive-pack v0, pack read/write with OFS/REF deltas, `:zlib`, `:crypto` SHA-1 | ours | written here (~3–4k LOC with tests) | app DB + `Ket.Storage`, multi-node | **chosen** |
| Bundle `git` (GPL-2.0-only) and run `git http-backend` as a subprocess | separate program in the image (aggregation) | complete | on-disk bare repos: a second source of truth, needs a disk owner under Helm | fallback if the pure implementation slips |
| libgit2 / `git2-rs` NIF | GPL-2.0 with linking exception | libgit2 has no server transport | — | no |
| gitoxide (`gix-*`, MIT/Apache-2.0) NIF | compatible | client-side protocol only | — | `gix-pack` only if pack handling misses R18 (R-17) |

Why pure Elixir: repos are small (scripts ≤ 1 MB of source each), the protocol subset is small and stable (git ≥ 2.26 defaults to protocol v2 for fetch; push has no v2), and it keeps one source of truth. Fetch packs use **no deltas**: objects are stored zlib-deflated, so a pack entry is the stored bytes plus a header. The `git` binary is a CI-only dependency (`git-interop`, 01 §3.4). SSH transport is later (#189); write-back to a forge comes with the forge-primary mode (14 §7, R-32).

### 21.3 Data model

Objects are content-addressed per project; versions dedupe by `(script_id, tree_sha)` (§9.1), so promotion staging → production copies nothing and rebuilds nothing.

```sql
CREATE TABLE git_repos (                       -- repo_
  id uuid PRIMARY KEY, project_id uuid NOT NULL UNIQUE REFERENCES projects(id),
  default_branch text NOT NULL DEFAULT 'main',
  settings jsonb NOT NULL DEFAULT '{}',        -- {"protected":["main","release/*"],"max_branches":100}
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);

CREATE TABLE git_objects (
  project_id uuid NOT NULL, sha bytea NOT NULL,          -- SHA-1, 20 bytes
  type smallint NOT NULL,                                -- 1 commit, 2 tree, 3 blob, 4 tag
  size integer NOT NULL,
  data bytea,                                            -- zlib-deflated body when ≤ 64 KiB
  storage_key text,                                      -- Ket.Storage 'git-objects/<sha>' otherwise
  inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (project_id, sha));

CREATE TABLE git_refs (
  repo_id uuid NOT NULL REFERENCES git_repos(id), name text NOT NULL,   -- 'refs/heads/env/production'
  sha bytea NOT NULL, version bigint NOT NULL,                          -- CAS on update
  updated_by text NOT NULL, updated_at timestamp(6) NOT NULL,
  PRIMARY KEY (repo_id, name));

CREATE TABLE git_ref_log (
  id uuid PRIMARY KEY, repo_id uuid NOT NULL, name text NOT NULL,
  old_sha bytea, new_sha bytea, actor text NOT NULL,
  via text NOT NULL CHECK (via IN ('push','dashboard','api','remote','system')),
  deployment_ids jsonb NOT NULL DEFAULT '[]', deploy_request_id uuid, inserted_at timestamp(6) NOT NULL);

CREATE TABLE deploy_requests (                 -- dpr_: a deploy waiting for the env's approval gate (01 §4.5)
  id uuid PRIMARY KEY, env_id uuid NOT NULL REFERENCES environments(id), repo_id uuid NOT NULL REFERENCES git_repos(id),
  branch text NOT NULL,                        -- 'env/production' (env set) or a free branch (branch deployments)
  commit_sha bytea NOT NULL,
  changes jsonb NOT NULL,                      -- [{"script":"scr_..","version":"scv_..","op":"deploy"|"end","track":"stable"|"canary","rollout_bp":1000}]
  cap_diff jsonb NOT NULL DEFAULT '{}',        -- non-empty → the approver also needs scripts:grant
  source text NOT NULL CHECK (source IN ('push','dashboard','api','remote','flag')),
  status text NOT NULL CHECK (status IN ('pending','applied','rejected','superseded','failed')),
  reason text, created_by text NOT NULL, decided_by text,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
CREATE UNIQUE INDEX deploy_requests_one_pending ON deploy_requests (env_id, branch) WHERE status = 'pending';

CREATE TABLE git_remotes (                     -- rmt_
  id uuid PRIMARY KEY, repo_id uuid NOT NULL REFERENCES git_repos(id),
  url text NOT NULL,                           -- https only in v1
  auth_secret text,                            -- name of a project secret (§11): token / deploy token
  path_prefix text NOT NULL DEFAULT '',        -- subdirectory of the remote repo that holds scripts/
  branch_map jsonb NOT NULL,                   -- [{"remote":"main","local":"env/staging"},{"remote":"feature/*","local":"$1"}]
  auto_deploy text NOT NULL DEFAULT 'off' CHECK (auto_deploy IN ('off','canary','stable')),
  webhook_id uuid,                             -- whk_ incoming webhook that triggers a sync
  poll_seconds integer NOT NULL DEFAULT 300,
  state jsonb NOT NULL DEFAULT '{}',           -- last remote shas, last error
  created_by text NOT NULL, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL);
```

Repo layout (only `scripts/` is interpreted in v1; other files are kept and ignored):

```
ket.json                        # optional: {"apiVersion":"2026-11"}
scripts/<slug>/script.json      # {"name": "...", "runtime": "js" | "elixir"}  (default js)
scripts/<slug>/index.ts         # js entry (or lib/*.ex for elixir, §13)
scripts/<slug>/package.json     # optional deps (§9.2)
scripts/<slug>/ket.lock         # optional; Ket also reuses the previous version's lock (§9.2 step 2.2), so no bot commits
```

Every version is a tree: versions created outside git (dashboard, CLI, agent) write their source files as git objects, so `tree_sha` is always set and every authoring path can be expressed as a commit.

### 21.4 Ref updates, deploys and deploy requests

One pipeline, `Ket.Git.Apply.ref_update(actor, repo, updates, opts)`, serves `git push`, dashboard saves and deploys, `git.commits.create`, `git.branches.promote` and remote syncs:

1. **Authorize** each ref per §21.1 (plus key `match.branch` and `surfaces`). Non-fast-forward on an env or protected branch → `ng <ref> non-fast-forward`.
2. **Diff and build**: changed `scripts/<slug>/` dirs by tree sha. Reuse the `script_versions` row with the same `(script_id, tree_sha)` if one exists, else run the §9.2 build (≤ 4 in parallel, progress as `remote: building scripts/foo ... ok` over side-band-64k). A new slug creates the script (`origin = 'git'`).
3. **Gate**: any build failure → the ref is not updated (`ng <ref> build failed: scripts/foo: <first diagnostic>`).
4. **Commit** in one app-DB transaction (≤ 100 ms): ref CAS on `version` (dashboard and pushes race safely; a lost race → `ng <ref> ref changed, fetch and retry`), `git_ref_log`, audit, `config_version += 1` where deployments change. `git push --atomic`: all refs or none.
5. **Deploy effects**, decided per affected environment E with the same gates as `scripts.deploy` (§9.3):
   - `env/E` moved: the changed dirs become deploy changes for E (a removed dir ends that script's deployment).
   - Free branch B moved: for every env E whose branch flags currently reference B (§21.7), B's changed dirs become branch-deployment changes in E. Envs that do not route B get nothing; the build is cached for later.
   - If E requires approval (01 §4.5), or the capability diff needs `scripts:grant` the actor lacks, or the actor lacks `scripts:deploy` on E: a **deploy request** (`dpr_`, status `pending`) is written in the same transaction. The push is **accepted** (`ok <ref>`) and prints `remote: deploy to production waits for approval: <dashboard url>`. A newer request for the same (env, branch) supersedes the pending one.
   - Otherwise the deployments are written now (same rows and PubSub as §9.3) and `refs/ket/deployed/E` moves.
6. **Push options** (receive-pack `push-options`): `-o ket.canary=10` deploys env-branch changes as a 10 % canary with the §9.5 auto-steps; `-o ket.message="..."` sets the deploy reason.

`deploy_requests.approve` (a second member: approver ≠ requester, interactive session, `scripts:deploy` on E, plus `scripts:grant` when `cap_diff` is non-empty) applies the stored changes in one transaction and moves `refs/ket/deployed/E`; `reject` marks it `rejected` and changes nothing live. The env branch keeps the rejected commit (Ket never rewrites history); the env page shows "env/production is N commits ahead of deployed", and the next push or a revert creates a new request. Dashboard deploys to a protected env produce exactly the same request (`source: 'dashboard'`), so "approval gates" mean one thing.

Dashboard and API: the script editor has a **branch picker** (`/scripts/$scriptId?branch=`); "Save" commits to the selected branch; "Deploy to <env>" commits to `env/<env>`. `scripts.deploy {version_id}` and `scripts.rollback` write a synthetic commit on `env/<env>` (author = actor, tree = the env tree with that dir replaced), so git history and `script_deployments` never diverge; a rollback is a new commit. On repo creation (or migration of an existing project) Ket synthesizes `env/<env>` from each env's stable deployments and `main` from production's tree.

Promotion between envs: `git push origin env/staging:env/production` (fast-forward, then step 5 for production) or `git.branches.promote {from: "env/staging", to_env: "production"}`.

**As built (Milestone B, #159).** `Ket.Scripts.GitDeploy` implements the `Ket.Git.Effects` behaviour that `Ket.Git.Apply.ref_update/4` takes as `effects:` (scripts depends on git, not the reverse); `Ket.Scripts.DeployRequests` holds `deploy_requests` (migration `20261127159000_create_deploy_requests`; `message` added: the `ket.message` deploy reason, `reason` is why it waits or the decision's).
- **Synthesis**: the first use of a repo writes `env/<env>` and `refs/ket/deployed/<env>` per live env (one commit of its live set; an empty tree when nothing runs) and `main` = production's commit **only when production runs something** (decided: a new project keeps an unborn `main`, so `git init` + first push works). Every later use (`GitDeploy.repo/1`, called by the git Ops and `KetWeb.Git`) gives a new env its refs the same way and deletes the refs of a deleted env. Versions from before git get their `tree_sha` written from their stored sources on first read; `script_versions.create` now writes its files as a tree (`files` + `package.json`), so every version has one.
- **Live set** (decided): per script its live canary's tree, else its live stable one's (paused and quarantined rows count). Invariant: the `scripts/` tree of `refs/ket/deployed/<env>` is the live set. Every deploy outside git (`scripts.deploy`, `scripts.rollback`, canary end and auto-rollback, `scripts.delete`) runs `GitDeploy.record/4`: a commit on `env/<env>` replacing the directories that changed since the deployed ref (author = the actor, `Ket` for the system), then the deployed ref follows. When the branch also carries a pending request, the deployed ref gets its own commit of the live set (parent: the previous deployed commit). Promote, pause, resume and quarantine change no tree.
- **Builds** run before the Op's transaction through the new optional `Ket.Op` callback `prepare/3` (after target, authz and confirm; `Ket.Ops` runs it outside the transaction, skipped inside an outer one): `GitDeploy.prebuild/3` builds every `scripts/<slug>/` directory of the new commits that has no ready or building version of its tree (a failed one is rebuilt, so a retry after an esm.sh outage works), ≤ 4 in parallel, in-process (`Ket.Scripts.Build.run/2`; tests use `Ket.Test.FakeBuilder` via `config :ket, Ket.Scripts.GitDeploy, builder:`). `script.json` gives `name`, `runtime` and an optional `entry`; `package.json` and `ket.lock` are the deps; other non-source files in a script dir are ignored. A version records `git_sha` (the commit) and the message `git <sha12>: <subject>`. Sources that cannot be built at all (an Elixir script, a missing entry) are stored as a `failed` version, so the gate reports them like build failures. The gate checks only directories that changed (against the old head for free branches, against the live set for env branches) and also refuses a directory that is not a slug.
- **Env branches**: created and deleted only with their env; fast-forward only even forced; `max_branches` and `git_repos.get.branches` do not count them. The deploy diff is computed against the live set (not the old head), so a push after a rejected request carries the rejected changes again. Changed dirs deploy stable; with `ket.canary=N` (push option, or `canary` on `git_commits.create` / `git_branches.promote`) a dir whose script already has a stable deploys as an N % canary with `auto_rollback.steps` = the steps of [25, 50, 100] above N; a new script deploys stable. A stable change ends a live canary of that script; a dir back at the stable tree only ends the canary. Removed dirs end both tracks (`superseded`). The pipeline approves directly when the env is unprotected and the actor has `scripts:deploy` on it and, for new capabilities, `scripts:grant` (agents never grant); otherwise the request is written and its first message says why. When the deployed ref reaches the env head, the pending request of that branch is `superseded`.
- **Requests**: `changes` items carry `base` (the live version at request time); approval fails the request (`failed`, the slugs in `reason`) when a script's live version is neither its base nor its target. Approvers: a member actor without a key (`key_id: nil`), not the requester; the requester may reject (withdraw) their own. Deployments applied from a request keep `created_by` = requester, `approved_by` = approver, `reason` = the request's message. A dashboard/API deploy to a protected env (and a rollback to an explicit `to_version_id`) commits onto `env/<env>` and writes a request whose changes are the whole diff of that commit against the live set; `scripts.deploy` then answers `{deployment: null, deploy_request, ready: false}`. Ops (added): `deploy_requests.list/get/approve/reject` (approve/reject `exposure: [:rest]`, `confirm: :always`), `git_branches.promote {env_id, from, canary?, message?}` (fast-forward, else a merge commit with `from`'s tree), `environments.protection_update {env_id, require_approval}` (`projects:admin`, REST only; `settings.require_approval` lists `scripts:deploy` and/or `flags:write`, the latter stored for the flag gate). `git_repos.get` lists per env its branch, head, deployed commit, `ahead` (commits not deployed), `protected` and the pending request. Ref results carry `messages` and `deploy_request_id`; the transport sends build progress as side-band progress and the deploy/request lines as `remote:` messages that `quiet` does not suppress. GC roots also include pending requests' commits.
- shortcut: branch deployments of free branches (envs whose branch flags route them, step 5) plug into `GitDeploy.check/3` with #160; until then a free branch is only built. The build progress is sent after the update, not streamed. A lost ref race between two Postgres transactions deploying to one env raises and rolls the Op back (the caller retries). The env page (`/settings/git`) and the editor branch picker are built by #101 (08 §2.5).

### 21.5 Protocol endpoints and auth

`KetWeb.PathDispatch` routes `^/[^/]+/[^/]+\.git/` to `KetWeb.Git` before the SPA fallback (project slugs may not end in `.git`; `projects.create` validates it):

| Request | Handler |
|---|---|
| `GET /<org>/<project>.git/info/refs?service=git-upload-pack` | v2 capability advertisement (`ls-refs`, `fetch` with `shallow`) |
| `POST /<org>/<project>.git/git-upload-pack` | `ls-refs`, `fetch` (wants/haves, `done`, `deepen`) |
| `GET /<org>/<project>.git/info/refs?service=git-receive-pack` | v0 ref advertisement with `report-status side-band-64k atomic ofs-delta push-options delete-refs` |
| `POST /<org>/<project>.git/git-receive-pack` | commands + pack → §21.4 |

- **Auth**: HTTP Basic. (a) Username = member email, password = login password (Argon2id verify; a successful verification is cached 5 min in ETS keyed by `sha256(email ‖ password ‖ org)` so a clone's 2–3 requests hash once). (b) Any username with an API key as password: `ket_pat_` or `ket_sat_` whose `surfaces` contain `git` (R-19). When the org requires 2FA or SSO (01 §4.4), (a) is refused and only (b) works, since git cannot do TOTP or SSO. Failures: `401` with `WWW-Authenticate: Basic realm="Ket"`, rate limited 10 per 5 min per IP + username.
- **Read** needs `scripts:read` on the project; `ls-refs` hides `env/<env>` and `refs/ket/deployed/<env>` of envs the actor cannot read. Write per §21.1.
- **Limits**: pack ≤ 50 MB, ≤ 100k objects, objects > 1 MiB spilled to a temp file while indexing, delta chain depth ≤ 50, push wall time ≤ 120 s (builds are cached by tree sha, so a retry is fast), `max_branches` default 100 per repo. SHA-1 only (no SHA-256 object format in v1).
- **Parity (R-3)**: git endpoints are protocol endpoints like `/i/v1`; every effect goes through Ops-level authz and audit (`via: git`), and the REST twins are `git.commits.create`, `git.refs.list`, `git.trees.get`, `git.blobs.get`, `git.branches.*` (§18).

**As built (Milestone B, #158).** Migration `20261125210000_create_git` (`git_repos`, `git_objects`, `git_refs`, `git_ref_log`; `deploy_requests` and `git_remotes` come with #159/#161) also adds `api_keys.surfaces` (01 §4.6), checked by `Ket.Keys.authenticate(token, "git")`. Modules: `Ket.Git.{Object, PktLine, Pack, Store, Walk, UploadPack, ReceivePack, Apply, Auth}`, `Ket.Git.Jobs.GC`, transport `KetWeb.Git` (`api` role).

**As built (Milestone B, #145).** Key grants apply to git like to every surface: the transport needs `scripts:read`/`scripts:write` on the project (`Ket.Git.can_read?/2`, `can_write?/2`, a `match.branch` grant counts), `Ket.Git.visible_refs/3` and `ref_visible?/3` hide branches the key's patterns do not match (`refs/ket/deployed/<env>` follows `env/<env>`), `Ket.Git.Apply` answers `ng <ref> the key's grants do not cover this ref` per ref (tags need a grant without a branch matcher), and an `env/<slug>` push checks `scripts:deploy` with the branch name. The key's IP allowlist is checked against the client address (`Ket.Ingest.client_ip/2`). A linked remote (§21.6) created with a key syncs as the newest live key of that key's rotation family (`Ket.Keys.family_actor/2`), with its grants as they are now.
- **Ops** follow the one-dot grammar: `git_repos.get`, `git_refs.list`, `git_refs.update` (**added**: move refs to stored objects; a push stores its pack and then runs this Op with `via: :push`, so authz and audit are the Op's), `git.log` (first-parent, optional `path` filter), `git_trees.get` (optional `recursive`), `git_blobs.get`, `git_commits.create`, `git_branches.create/delete`, `git_settings.update` (protected globs, `max_branches`, `default_branch`). Added (Milestone D, #173, repo browser): `git_trees.last_commits`, `git.blame`, `git_commits.get` (08 §13). Added (Milestone F, repo editor): `git_commits.create` `from_path` (renames and moves), `create` and `rebase` with 409 details `{head, conflicts}`; `git.log` `until` and `count` (08 §13).
- **Repo**: created empty on first use (default branch `main`, so a clone of a new project reports an empty repository); the env/`main` synthesis is #159. Until then `refs/heads/env/*` pushes answer `ng … cannot be pushed yet`, `refs/ket/*` is always Ket's, and `refs/tags/*` are accepted like free branches (`scripts:write`; protected globs apply to branches only). A push is fast-forward unless the client forces it; the default branch cannot be deleted.
- **Protocol**: upload-pack is v2 only: a v0 client gets `ERR` on `info/refs`; `want` must be a visible ref tip; `deepen`, `deepen-relative`, `deepen-since`, `shallow`, `include-tag`, `no-progress` work; `deepen-not` and `filter` answer `ERR`. Receive-pack accepts thin packs (REF_DELTA bases from the store), runs an fsck subset (no `.git`/`..` entries, known modes, sorted trees) and stores only objects reachable from the pushed tips. Push options: `ket.message` (≤ 1000 chars) and `ket.canary` (1..100) are validated and recorded in audit; any other `ket.*` option rejects the push; non-Ket options are ignored.
- **Auth**: the org settings `require_2fa` / `require_sso` (booleans in `orgs.settings`) refuse passwords. Keys must be `pat`/`sat` of the path's org; a `sat` has no permissions until #145 grants. The failure limit is per IP + username (429 with `retry-after`). Body size: `max_pack_bytes` + 1 MiB for the commands; gzip request bodies are inflated with the same bound.
- **Storage**: objects over 64 KiB deflated live under `git-objects/<project_id>/<sha>` (per project, so GC never deletes another project's file). Pack reading never recompresses whole objects; resolved delta objects over 1 MiB deflated spill to a per-push temp dir.
- **GC** roots: refs, `git_ref_log` of 90 days and `script_versions.tree_sha`; objects younger than a day are kept (an in-flight push); weekly cron `41 4 * * 0` on the `default` queue.
- shortcut: refs are read from the app DB per request, not from an ETS snapshot; R17 decides whether the snapshot is needed (harness `bench/git/advertise.exs`).

### 21.6 Linked remotes (GitHub / Gitea / GitLab)

- `Ket.Git.Client`: smart-HTTP v2 client (reuses the pack reader): `ls-refs` on the remote, then `fetch` with `deepen 1` of changed mapped branches, through `Ket.Egress` (SSRF guard; private networks allowed by default, OD-29). Auth: the token secret as Basic (`x-access-token:<t>` GitHub, `oauth2:<t>` GitLab, `<user>:<t>` Gitea; preset per host kind). HTTPS only in v1.
- Sync (`Ket.Git.Jobs.SyncRemote`, Oban unique per remote): triggered by the remote's webhook through the incoming-webhook infrastructure `/i/v1/hooks/:whk_id` with verification presets GitHub `X-Hub-Signature-256`, GitLab `X-Gitlab-Token`, Gitea `X-Gitea-Signature`; the payload only triggers a sync, content is always fetched. Fallback polling every `poll_seconds`.
- Import: the remote commit's subtree at `path_prefix` becomes a Ket commit on the mapped local branch (parent = local head, author from the remote commit, message `sync <url>@<sha12>: <subject>`, trailer `Ket-Remote-Sha:`), then §21.4 with actor `:system` on behalf of the link creator, whose permissions are re-checked on every sync (creator removed → link paused).
- `auto_deploy` matters when the local branch is an env branch: `stable` deploys, `canary` deploys as a canary with auto-steps, `off` always creates a deploy request. A protected env always gets a deploy request. Mapped local branches reject direct pushes (`ng <ref> mirrored from <url>`), so they never diverge. Write-back to the remote is the forge-primary mode of 14 §7 (R-32); a plain mirror link stays read-only.

**As built (Milestone B, #161).** Migration `20261128161000_create_git_remotes`; git cannot depend on scripts, so the rows, client and import are in git (`Ket.Git.{Remote, Remotes, Client, Mirror}`) and the sync is `Ket.Scripts.GitRemotes` with the jobs `Ket.Scripts.Jobs.SyncRemote` (queue `default`, unique per link while waiting, no retries: failures go to `state`) and `Ket.Scripts.Jobs.PollRemotes` (cron `* * * * *`, queues every link whose `poll_seconds` passed since `last_sync_at`).
- **Columns added**: `project_id`; `env_id` (the env whose value of the `auth_secret` project secret is the token and that holds the webhook endpoint; default production, since secrets and incoming webhooks are per env); `kind` (`github`/`gitlab`/`gitea`, guessed from the host: `github.com` → github, a host containing `gitlab` → gitlab, else gitea); `username` (the Basic user; presets `x-access-token`, `oauth2`, `ket` for Gitea, which should name the token owner); `canary_percent` (default 10, the `canary` percent); `enabled`; `last_sync_at`. `poll_seconds` is 0 (webhook only) or 60..86400.
- **Branch map** (decided): `[{remote, local}]`, first match wins; `*` in `remote` captures (lazily), `$1`..`$9` in `local` insert captures. `env/<env>` only as a literal of an existing env (a template never yields `env/*`); a literal local belongs to one link per project. **Mirrored** = literal locals plus every local branch a link imported into (`state.branches`), of enabled links; `Ket.Git.Apply` answers `ng mirrored from <url>` to any update not `via: :remote`/`:system` (pushes, `git_commits.create`, `git_refs.update`, `git_branches.*`). Dashboard deploys still commit onto a mirrored env branch through `GitDeploy.record/4`; the next import's parent is that head, so nothing diverges. A template-mapped free branch whose remote branch disappeared is deleted; literal and env branches stay.
- **Client**: `GET info/refs` (an optional `# service=` section, `version 2` required), `ls-refs` with `ref-prefix refs/heads/`, one `fetch` of all changed tips with `ofs-delta`, `no-progress`, `deepen 1` (when `fetch=shallow` is advertised), `done`; the pack goes through `Ket.Git.Pack.read/2` (spill dir per sync). Egress: private networks allowed, loopback/metadata blocked; `config :ket, Ket.Git.Client, allow_http:, allow_hosts:` (tests). Redirects are not followed. Response ≤ 51 MiB, 120 s per request. Error texts never carry tokens or bodies.
- **Import**: only the subtree's objects are stored (fsck subset on its trees); a remote change outside `path_prefix` adds no commit (`unchanged`); a missing `path_prefix` is a branch error. The ref moves in its own transaction per branch as the creator actor (`via: :remote`, deploy reason `sync <url>@<sha12>`); audit `git_remotes.sync` as `system` on behalf of the creator. `auto_deploy: off` is a new `GitDeploy` approval reason. A remote sha already imported without error is skipped; a failed branch is retried on the next sync. `GitDeploy.prebuild/3` now builds one slug's trees in turn (two branches carrying the same new script raced on its row).
- **Webhooks**: the link's endpoint is an ordinary `whk_` of `env_id` (scheme = `kind`, secret generated and returned once by `git_remotes.create`); the edge verifies it with the new `Ket.Webhooks.verify_incoming/4` (no 48 KiB / UTF-8 limit, nothing stored) and queues the sync instead of `webhooks.receive`; a delivery while a sync waits is logged `duplicate`. A paused link's webhook is still accepted; its sync answers `paused`.
- **Creator**: a member (`mem_`) with `scripts:write` on the project, else the link pauses (`enabled: false`, `state.paused_reason`); `git_remotes.update {enabled: true}` re-arms it and the link acts as the caller from then on. Deploy requests from a sync have `created_by` = the creator, so the approver is another member.
- **Alerts**: the third consecutive failed sync sends webhook event `git_remote.failing` (env `env_id`) and telemetry `[:ket, :git, :remote, :failing]`; the next clean one `git_remote.recovered`.
- **Ops** (added): `git_remotes.create/update/delete/list/get` and `git_remotes.sync` (the plan's `sync_now`; runs the sync in `prepare/3` and answers per branch `ok`/`unchanged`/`ng`/`deleted`/`forgotten`; `wait: false` queues it). Create/update/sync `risk: :egress`, permission `scripts:deploy`; `auth_secret`/`token` also need `secrets:write`; `token` (sensitive) stores the value in `auth_secret` for `env_id`.
- Tests run against a local bare repo served by the real `git upload-pack --stateless-rpc` (`Ket.Test.FakeGitRemote`, tagged `git_interop`), not GitHub/GitLab/Gitea containers (Milestone B ruling). R20 harness: `bench/git/remote_sync.exs` (not run).
- **As built (Milestone B, review fixes)**: without a new `token`, naming an existing secret or changing `url`/`env_id`/`username`/`kind` of a link that has one needs `secrets:reveal` (human-only), since the sync sends the stored value; a sync holds a cluster lock per link (`:global`), a second answers `busy` and its job snoozes; a template result on a branch another link owns or that exists without this link having imported it is `skipped` (not recorded); a gone remote branch deletes its local branch only while the head is the imported commit, and a branch that only stops mapping is `forgotten`; a new `kind` recreates the webhook endpoint (new secret); remote branch names that are not UTF-8 are ignored and remote error texts are made valid UTF-8 before they are stored.
- shortcut: the link token is a member-created project secret; scoped key grants (#145) and the env page / link editor (#101) plug in later.

### 21.7 Branch routing (`branch` flags, R-15)

A `branch` flag (05 §2.1) routes invocations of the scripts and hooks in its **scope** to branch deployments. There may be any number of branch flags per project; each has:
- `branch_scope`: a list of selectors `"<script-glob>"` or `"<script-glob>#<hook-glob>"` (glob `*` only), e.g. `["checkout", "pricing-*#http.route:*"]`.
- `branch_priority`: an integer, unique among the project's branch flags (lower wins ties).
- Variant values: a branch name (shorthand for `{"base": name}`), `{"base": "<branch>" | null, "scripts": {"<slug>": "<branch>"}}` (per-script overrides from other branches), or `null` (no routing: the control variant).

**Resolution** for one handler (script `s`, hook `h`) of an invocation in env E:
1. Candidates = enabled branch flags in E with a selector matching `(s, h)`, ordered by the **specificity** of their best matching selector — 3: literal script and literal hook; 2: literal script (no hook or a hook glob); 1: script glob and literal hook; 0: script glob only — then by `branch_priority` ascending.
2. For each candidate in order: `v` = its variant for this invocation (evaluated once per invocation, memoized; units per its `bucket_by`; no user → its default rule, 05 §4.2). `b = v.scripts[s] ?? v.base`. If `b` is null, or E has no active branch deployment of `s` from `b`, continue with the next candidate.
3. The first candidate that yields a deployment wins; if none does, the handler comes from the env set (`env/E`). A script that exists only on a branch takes part the same way: its handlers run only for users routed to that branch.

So routing is deterministic per (unit, flag versions), and a missing script always falls back. Exposures of branch flags are logged (deduped), so branch A/B tests use the experiments engine (05 §8).

**Snapshot and cost**: `registry({:scripts, E})` stores, per (script, hook), the ordered candidate list (usually empty), plus `by_selection`, a per-env LRU (1024 entries) from `{hook_id, variant tuple}` to the handler list. With no branch flag in scope a dispatch pays nothing; otherwise it pays one F2 evaluation per in-scope flag (budget R16). Version affinity (§3.3) is unchanged: branch versions are more `version_key`s on the same rendezvous hash; on `deploy:` and `cfg:` changes the prewarmer loads every branch version some served variant routes to.

**Routing is a deploy**: changing a branch flag's env state in E (`flags.update`, `flags.toggle`, scheduled changes, scripts' `setState`) needs `flags:write` **and** `scripts:deploy` on E. A branch that becomes referenced gets branch deployments in E through §21.4 step 5 (capability gate, env approval → deploy request with `source: 'flag'`); a branch no longer referenced by any variant has its deployments in E ended. Deleting a branch referenced by a flag is allowed with a warning listing the flags; the flag page shows `branch_missing` per env.

**As built (Milestone C, #160).** `Ket.Scripts.BranchRouting`. Variant values are validated (a free branch name, `env/*` refused; `scripts` keys are slugs, at most 50); a branch flag without variants gets one control `off: null`; `client_visible` defaults to (and must be) false; `branch_priority` is 0..1000000. "Served variants" (what gets branch deployments) are the off variant plus what the default serve, rules (`serve`, split arms with weight > 0) and targets name, of enabled flags; disabled flags route nothing. A selector's hook glob also matches the hook's `.background` twin. Every state write of a branch flag (and a definition change of an enabled one) re-syncs the env in the same transaction through the `Ket.Flags.Store` config callback `branch_routing` (Ket.Flags cannot depend on Ket.Scripts); a directory the branch has without a ready version keeps its current deployment. Gates are the push gates (`GitDeploy.approval/5`); a routing deploy request uses request branch `ket/branches` (one pending per env, superseded by the next routing change; its `commit_sha` is all zeros) and change maps carry `branch`. Dispatch evaluates in-scope flags through the flag snapshot without the User Store/profile fill (rules see `user.appId`/`user.id` only), logs `$flag_exposure` with `$eval_source: "dispatch"` (deduped per node with `/f/v1`), and reads branch handlers from the registry's `routing` (compiled only when the env has branch deployments). `Dispatch.resolve/3` returns the handlers an invocation would run. Shortcuts: no `by_selection` LRU (selection is recomputed per invocation from the precompiled candidate lists); branch deployments' cron hooks are not scheduled; the flag page's `branch_missing` is dashboard work (track F). R16 harness: `bench/scripts_dispatch_branch.exs`.

### 21.8 Failure modes

Push interrupted → no ref moved; unreferenced objects are collected weekly by `Ket.Git.Jobs.GC` (reachability from all refs, open deploy requests and `git_ref_log` of the last 90 d). esm.sh down → build fails → the ref is rejected with the diagnostic. Remote unreachable → `state.error`, alert after 3 failures, deploys unaffected. A deploy request whose env changed underneath (a newer deploy) is applied as a fresh diff against the live set or marked `failed` with the conflicting scripts. SHA-1 collision attacks are out of scope (pushers are trusted members, R-1). Budgets R17–R20.

**Added (Milestone C, #70).** `flags.flag(k).schedule(patch, {at, comment?, dryRun?})` and `flags.flag(k).scheduledChanges()`, `flags.scheduledChanges()`, `flags.scheduledChange(id).get/update/cancel` (scheduled changes, 05 §5.3; bridge ops `flags.schedule_change`, `flags.update_scheduled_change`, `flags.cancel_scheduled_change`, `flags.get_scheduled_change`, `flags.list_scheduled_changes`) and `flags.flag(k).rollout(ruleId).checkGuards({dryRun?})` (bridge op `flags.check_rollout_guards`, 05 §5.2); `RolloutPlan` gains `started_at`, `guards_checked_at`, `guard_results`. Writes need `flags: "write"` and are refused to request-path hooks. In an environment whose protection lists `flags:write` a script's gated write becomes an approval request (`approval_required`), like any other caller's.

---

## 22. Scratchpad: run a script once, as yourself (R-23, 2026-11-22)

Owner: "a js scratchpad ... write a script and run it with your user capabilities without saving ... see logs instantly ... add the current page data as a context".

- **Op `scripts.scratch_run`** (env-scoped, permission `scripts:test`, risk `read` unless writes are allowed): input `{env_id, source, lang: ts|js, context?: {kind, id}, allow_writes?: bool, timeout_ms? (≤ 30 000), args?}`. The source is bundled in memory by the §9.2 pipeline (esm.sh imports allowed, pinned for the run only) and invoked once on the pool as entrypoint `scratch` — no `script_versions` row, no deployment, nothing stored except an audit row and a short-lived log buffer.
- **Capabilities = the caller's permissions.** The bridge ceiling for a scratch invocation is the member's (or key's) permission set in that env, intersected with the bridge op catalog. Without `allow_writes` only read ops are allowed (every write op answers `forbidden` with `details.reason: "scratch_read_only"`); with `allow_writes` writes are allowed and, in a `production` env, the Op needs `confirm: true` (the dashboard asks). Writes are audited as the member with `via: "scratchpad"` and the run id.
- **Live logs**: `scripts.scratch_run` returns `{run_id}` at once; `GET /api/v1/environments/:env_id/scratch_runs/:run_id/stream` (SSE, also an Op `scripts.scratch_stream`) streams `log` (console.*), `call` (each bridge op with duration and outcome, args redacted like §14), `result` (the return value, JSON, ≤ 1 MiB) and `error` events, then `done` with CPU/wall time. The buffer is kept 10 min on the running node for reconnects (`Last-Event-ID`); `scripts.scratch_cancel` kills the invocation.
- **Page context**: `utils.scratchpad.user(id)`, `.event(uuid)`, `.flag(key)`, `.cohort(id)`, `.insight(id)`, `.crash(id)`, `.session(id)` and (added Milestone F, owner item 3g) `.dataset(id)` (an eval dataset with its first 200 entries in the import format, what `dataset.preprocess` sees) load the entity through the normal read Ops (so the caller's permissions apply), and `utils.scratchpad.current()` returns the `context` the run was started with (`{kind, id, data}`). Typed in `@ket/script-types` under `ScratchpadUtils`; only available to the `scratch` entrypoint.
- **Limits**: CPU and wall time (default 10 s, max 30 s), memory per the pool, egress per §5.5, per-member rate limit (30 runs/min) and at most 3 concurrent runs per member; `ket_scripts_scratch_runs_total{outcome}`.
- **Save as script**: Op `scripts.scratch_promote` creates a script draft from the source (the dashboard opens it in the editor).
- `ket scratch <file>` in `@ket/cli` runs a local file the same way against an instance.


**As built (Milestone D, #171).** `Ket.Scripts.Scratch` and its per-run process `Ket.Scripts.Scratch.Run`; Ops `scripts.scratch_run` (`POST /api/v1/environments/:env_id/scratch_runs`), `scripts.scratch_stream` (`GET .../scratch_runs/:run_id/stream`: SSE with `accept: text/event-stream`, else the buffered page `{events, done, next}` after `after`, so MCP, batch and pollers read it too), `scripts.scratch_cancel` (`POST .../:run_id/cancel`) and `scripts.scratch_promote` (`POST .../scratch_runs/promote`). Decisions the text leaves open:
- Permission `scripts:write` (as `scripts.test`; `scripts:test` is not a registered permission). `scripts.scratch_run` is `risk: read` with `audit_read`: its one audit row is `read:scripts.scratch_run` with the run id, lang, `allow_writes`, context and the source's sha256 and size (not the source). The run id is an `inv_` id. Only the caller who started a run (same actor kind and id) can stream or cancel it; anyone else gets `not_found`.
- The source is a function body: top-level `await` and `return` (the result) work; static imports (also npm, resolved through esm.sh without a lock) are hoisted onto line 1 with the function header, so line numbers stay. `Ket.Scripts.Build.scratch_bundle/2` runs steps 1-3 of §9.2 in a temp dir; the bundle is served to workerd under `inv_…:<sha12>:<env>` only while the run lasts. The shim's `scratch` entrypoint skips the ctx (no `ctx`; config and models are not loaded), captures `console.*` into the run's log, streams every log line with `log.flush` per microtask turn and settles every floating call before answering, so `done` comes after the last event.
- Ceiling: each bridge catalog capability whose permission the caller holds in the env (`kv:*` as `users:*`, `policies:*` as `experiments:*`), plus `connectors:read|write` (connector access as for an Elixir hook) and `secrets:read` (needed for `secrets.get`). Op-backed bridge ops run as the caller (`via: "scratchpad"`, the run id as audit `request_id`), so R-19 key grants apply too; non-Op writes (KV, user props, events, computed, flag overrides) get an audit row `bridge:<op>` from the bridge. Read-only means: every op with a non-`read` capability or backed by a non-`read` Op is refused, connectors only read and `ext.call` (effects unknown) is refused. `net.fetch` stays allowed (egress per §5.5). A caller without `pii:read` gets PII-tagged values masked (OD-26) in what non-Op bridge handlers answer the run; Op-backed ops mask their own output.
- `utils.scratchpad.current()` is async (it loads the context's entity when called), `utils.scratchpad.args()` returns the run's `args`; the loaders use bridge op `scratchpad.load {kind, id}` → `users.get`, `events.list {uuid}` (first row), `flags.get`, `cohorts.get`, `insights.get`, `crashes.get`, `events.list {session_id}` (`{id, events oldest first, truncated}`; at most 1000). [added] `events.list` takes `uuid` and `session_id` filters (all retention).
- Events: `{id, event, ts, data}` (ids 1, 2, ...); `log` `{level, message, attrs?, at}`, `call` `{op, args (secret values and secret-looking text redacted, ≤ 1 KB), status, us}`, `result` `{value}`, `error` `{name, message, stack?, diagnostics?}`, `done` `{status: ok|error|timeout|killed|cancelled|build_failed, wall_ms, build_ms, cpu_ms, bridge_calls, dropped}`; at most 2,000 log and call events per run. SSE: `Last-Event-ID` or `?after=` resumes, a ping every 15 s re-runs the Op (a run gone or access lost ends the stream with `event: error`).
- Limits: the bridge limits of a run are 1,500 calls (log flushes included), 20 `net.fetch`, 50 `appdb.query`; the per-caller rate is a token bucket (30, then one per 2 s) on the node that takes the request (shortcut: per node), the 3-at-once limit is cluster-wide (pg group). Cancel moves the invocation's deadline to the past: its bridge calls fail at once, a busy isolate is killed by the watchdog, an awaiting one runs to its own deadline without authority.
- `scripts.scratch_promote` creates a new script (`slug`, `name`) or a version of `script_id` whose `index.ts` is the body as `export async function main()`, imports hoisted, built and not deployed.
- `ket scratch <file> [--env] [--write [--confirm]] [--context kind:id] [--args json] [--timeout ms] [--json] [--save slug]` streams the events (resuming a dropped stream after the last id) and exits 0 when the run is `ok`.
- Added (Milestone F, #174): `scripts.scratch_stream` takes `wait_ms` (≤ 30 000): the call waits for the run's `done` before answering (the agent helper reads its run in one call). A run started by an agent actor belongs to the member it acts for (same stream, same limits).
