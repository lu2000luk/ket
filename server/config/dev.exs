import Config

# a fixed dev keyring for Ket.Vault; production sets KET_ENCRYPTION_KEYS (01 §13)
config :ket, Ket.Vault, keys: [{"dev", :binary.copy(<<7>>, 32)}]
