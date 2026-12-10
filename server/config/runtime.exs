import Config

prod? = config_env() == :prod

# `bin/ket eval` (Ket.CLI through bin/ket-entry, 11 §9): a config error is kept for the command to report instead of
# halting, so `ket help`, `ket secrets put` and `ket doctor` work before the install is fully configured; the disk
# preflight is `ket doctor`'s job there
# the single-file binary (Burrito, 11 §11) has no release script: Ket.CLI.Standalone reads its arguments, a command
# other than `start` is a CLI run like `bin/ket eval`; the binary's defaults (data dir under $HOME, bundled sidecars)
# fill the unset vars
standalone? = Ket.CLI.Standalone.standalone?()
cli? = System.get_env("RELEASE_COMMAND") == "eval" or Ket.CLI.Standalone.cli?()

# tests keep objects under _build: the default /var/lib/ket/objects is root-only on a non-root CI runner
env =
  if config_env() == :test,
    do:
      Map.put_new(
        System.get_env(),
        "KET_STORAGE_URL",
        "file://" <> Path.join(Mix.Project.build_path(), "objects")
      ),
    else: System.get_env()

env = if standalone?, do: Ket.Config.standalone_env(env), else: env

# first start of the binary with nothing configured: print the smallest single-node setup and exit 1
first_run = fn env ->
  if standalone? and not cli?,
    do: Ket.Config.first_run(env, env["KET_DATA_DIR"]),
    else: :ok
end

# dev (`just dev`, scripts/dev-win) edits plugin sources and restarts from the dashboard unless the env says otherwise
env =
  if config_env() == :dev,
    do: Map.put_new(env, "KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS", "true"),
    else: env

# Railway (27 §4): detected from RAILWAY_* unless KET_RAILWAY=off; PORT and Railway's OTLP receiver fill unset vars
railway = Ket.Railway.Env.read(env)
{env, railway_adapted} = Ket.Railway.Env.adapt(env, railway)

result =
  with {:ok, env} <- Ket.Config.with_secrets_dir(env),
       :ok <- first_run.(env),
       {:ok, boot} <- Ket.Config.from_env(env, prod?: prod?),
       :ok <- if(prod? and not cli?, do: Ket.Config.preflight(boot), else: :ok),
       do: {:ok, boot}

case result do
  {:ok, boot} ->
    config :ket, :boot, boot

    config :ket, Ket.Railway,
      env: railway,
      adaptations: railway_adapted ++ Ket.Railway.Env.boot_adaptations(railway, env, boot),
      api_url: boot[:railway_api_url],
      bootstrap_token: boot[:railway_token]

    # Ket's own traces (08 §8.2): exported only when KET_TELEMETRY_OTLP_ENDPOINT is set
    {otel, otel_exporter} = Ket.Telemetry.Otel.config(boot)
    config :opentelemetry, otel
    if otel_exporter != [], do: config(:opentelemetry_exporter, otel_exporter)

    config :ket, :ingest,
      max_inflight: boot[:ingest_max_inflight],
      trusted_proxies: boot[:ingest_trusted_proxies],
      skew_threshold_ms: boot[:ingest_skew_threshold_ms],
      sync_hook_max_ms: boot[:ingest_sync_hook_max_ms],
      region_header: boot[:ingest_region_header],
      region_subdivision_header: boot[:ingest_region_subdivision_header],
      geoip_db: boot[:geoip_db],
      geoip_asn_db: boot[:geoip_asn_db],
      geoip_auto_update: boot[:geoip_auto_update],
      wal_dir: boot[:wal_dir],
      wal_max_bytes: boot[:wal_max_bytes],
      wal_fsync: boot[:wal_fsync],
      crash_spool_max_bytes: boot[:crash_spool_max_bytes],
      crash_spool_retention_s: boot[:crash_spool_retention_s]

    config :ket, Ket.AI, catalog_sync: boot[:ai_catalog_sync]
    config :ket, Ket.AI.Cache, max_mb: boot[:ai_resp_cache_mb], valkey_url: boot[:valkey_url]
    config :ket, Ket.Scripts.Dispatch.Cache, max_mb: boot[:hook_cache_max_mb]

  {:hint, text} ->
    IO.puts(:stderr, text)
    System.halt(1)

  {:error, message} when cli? ->
    config :ket, :config_error, message

  {:error, message} ->
    IO.puts(:stderr, "ket: invalid configuration: " <> message)
    System.halt(1)
end
