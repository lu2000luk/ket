import Config

config :logger, level: :warning

config :ket, start_admin: false

# runtime tests start their own Ket.Scripts.Runtime against the workerd binary (test/ket/scripts)
config :ket, start_runtime: false

# the public listener would collide on the fixed port; edge tests start their own on port 0
config :ket, start_public: false
config :ket, :ingest, wal: Ket.IngestWALMemory

# the flag snapshot recheck (anti-entropy) would query the sandboxed DB from its own process; tests call recheck/0
config :ket, Ket.Flags.Snapshot, recheck_ms: :infinity
