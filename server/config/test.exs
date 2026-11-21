import Config

config :logger, level: :warning

config :ket, start_admin: false

# runtime tests start their own Ket.Scripts.Runtime against the workerd binary (test/ket/scripts)
config :ket, start_runtime: false

# the public listener would collide on the fixed port; edge tests start their own on port 0
config :ket, start_public: false

# tests stop and restart role subtrees themselves; Ket.Roles.Keeper would race them
config :ket, start_role_keeper: false
config :ket, :ingest, wal: Ket.IngestWALMemory
