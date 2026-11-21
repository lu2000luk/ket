import Config

config :logger, level: :warning

config :ket, start_admin: false

# runtime tests start their own Ket.Scripts.Runtime against the workerd binary (test/ket/scripts)
config :ket, start_runtime: false
