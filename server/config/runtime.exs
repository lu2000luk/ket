import Config

prod? = config_env() == :prod

# `bin/ket eval` (Ket.CLI through bin/ket-entry, 11 §9): a config error is kept for the command to report instead of
# halting, so `ket help`, `ket secrets put` and `ket doctor` work before the install is fully configured; the disk
# preflight is `ket doctor`'s job there
cli? = System.get_env("RELEASE_COMMAND") == "eval"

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

result =
  with {:ok, env} <- Ket.Config.with_secrets_dir(env),
       {:ok, boot} <- Ket.Config.from_env(env, prod?: prod?),
       :ok <- if(prod? and not cli?, do: Ket.Config.preflight(boot), else: :ok),
       do: {:ok, boot}

case result do
  {:ok, boot} ->
    config :ket, :boot, boot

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

  {:error, message} when cli? ->
    config :ket, :config_error, message

  {:error, message} ->
    IO.puts(:stderr, "ket: invalid configuration: " <> message)
    System.halt(1)
end
