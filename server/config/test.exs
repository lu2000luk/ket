import Config

config :logger, level: :warning

# the edge role's GeoIP loaders find no database in tests (Ket.Ingest.GeoTest loads the fixtures)
config :locus, log_level: :none

config :ket, start_admin: false

# runtime tests start their own Ket.Scripts.Runtime against the workerd binary (test/ket/scripts)
config :ket, start_runtime: false

# the ket-symbolizer sidecar of jobs nodes; Ket.Crashes.SymbolizerTest starts its own against the built binary
config :ket, start_symbolizer: false
# the KRM self-monitor runs only where a test starts it (Ket.Krm.LocalTest)
config :ket, start_krm_local: false

# the public listener would collide on the fixed port; edge tests start their own on port 0
config :ket, start_public: false

# tests stop and restart role subtrees themselves; Ket.Roles.Keeper would race them
config :ket, start_role_keeper: false
config :ket, :ingest, wal: Ket.IngestWALMemory

# the flag snapshot recheck (anti-entropy) would query the sandboxed DB from its own process; tests call recheck/0
config :ket, Ket.Flags.Snapshot, recheck_ms: :infinity

# the edge role's crash issue writer flushes only when a test calls Ket.Crashes.IssueWriter.flush/0
config :ket, Ket.Crashes.IssueWriter, flush_ms: :infinity

# KRM contact times: tests call Ket.Krm.Presence.flush/0 (26 §9.1)
config :ket, Ket.Krm.Presence, tick_ms: :infinity

# Cloudflare destination counters: tests call Ket.Cloudflare.State.flush/0
# (exceptions: off unless a test asks for `:sync`, else each would leave a task behind)
config :ket, Ket.Cloudflare, flush_ms: :infinity, exceptions: :off

# tests that need the script_invocations / script_logs writer start their own (Ket.Scripts.ObserveTest)
config :ket, Ket.Scripts.Observe, writer: false

# tests that need the ai_requests / ai_bodies writer start their own (KetWeb.AIObserveTest)
config :ket, Ket.AI.Observe, writer: false

# the per-env OTLP exporter: Ket.Otel.ExportTest starts its own
config :ket, Ket.Otel.Export, enabled: false

# kept request traces stay out of the memory WAL other tests read; the trace store tests turn it on
config :ket, Ket.Traces.Store, enabled: false

# the satisfaction writer (04 §13.3) is started by the tests that need it (Ket.AI.SatisfactionStoreTest)
config :ket, Ket.AI.Satisfaction, writer: false

# no ClickHouse counter bootstrap in tests (Ket.Scripts.EventHooksTest sets a fake source)
config :ket, Ket.Scripts.EventHooks, counts_source: nil

# a fixed test keyring for Ket.Vault (KET_ENCRYPTION_KEYS is unset in tests)
config :ket, Ket.Vault, keys: [{"test", :binary.copy(<<9>>, 32)}]

# git password logins (Ket.Git.Auth) hash with the cheapest Argon2id parameters in tests
config :argon2_elixir, t_cost: 1, m_cost: 8

# git pushes build their script dirs (Ket.Scripts.GitDeploy.prebuild/3) with a stand-in that reads the manifest
# from comments; Ket.Scripts.GitDeployTest's real-build test switches to Ket.Scripts.Build
config :ket, Ket.Scripts.GitDeploy, builder: Ket.Test.FakeBuilder

# UI Kit pushes validate items without compiling them; Ket.UiKit.CompileTest turns the compiler on with a fixture
# vendor directory and a stand-in Tailwind binary
config :ket, Ket.UiKit, compile: false

# alert node metrics (12 §4.2): tests record snapshots themselves; no 15 s publisher
config :ket, Ket.AlertRules, node_metrics_ms: false

# the delivery log batcher (05 §2.4 `deliveries`): tests read the app-DB rows and the telemetry event instead
config :ket, Ket.Messaging.Log, enabled: false
