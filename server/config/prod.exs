import Config

# Debug logging prints query params, which include secrets.
config :logger, level: :info

config :ket, :ingest, wal: Ket.Ingest.WAL.Disk
