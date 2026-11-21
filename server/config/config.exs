import Config

# Adapter-neutral migration defaults (01 §5.3): ID-typed primary/foreign keys, usec UTC timestamps.
config :ket, Ket.Repo.PG,
  priv: "priv/repo",
  migration_primary_key: [type: :uuid],
  migration_timestamps: [type: :utc_datetime_usec]

config :ket, Ket.Repo.Lite,
  priv: "priv/repo",
  # Oban picks its migrator by adapter module and does not know ours
  migrator: Oban.Migrations.SQLite,
  migration_primary_key: [type: :binary, null: false],
  migration_timestamps: [type: :utc_datetime_usec]

# os_mon only for disksup (the WAL free-disk gate, Ket.Ingest.WAL.Log)
config :os_mon, start_cpu_sup: false, start_memsup: false

import_config "#{config_env()}.exs"
