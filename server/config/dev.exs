import Config

# a fixed dev keyring for Ket.Vault; production sets KET_ENCRYPTION_KEYS (01 §13)
config :ket, Ket.Vault, keys: [{"dev", :binary.copy(<<7>>, 32)}]

# the edge needs a write-ahead log, else ingest falls back to WAL.Unavailable and answers 503 (prod.exs sets the same)
config :ket, :ingest, wal: Ket.Ingest.WAL.Disk
