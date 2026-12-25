# Instance settings

Most of Ket's configuration comes from `KET_*` environment variables read at boot. About thirty of them can also
be stored in the instance and changed from the dashboard or the API, without touching the server. This page
covers those settings and the rest of the **Instance admin** area.

Instance admins are the org's `owner` and `admin` members ([How access works](access.md#who-is-an-instance-admin)).

## Where a value comes from

For each storable setting, Ket takes the first of:

1. **The environment variable**, when it is set. It wins, and the dashboard shows the setting read-only.
2. **The stored value**, saved by an instance admin.
3. **The default.**

A setting is either *live*, applied on every node at once, or *restart*, applied when its process starts again.
Every change is validated like the variable would be, and audited.

Variables that are not storable (database URLs, secrets, roles, ports) only come from the environment. The
[environment variable reference](../reference/env-vars.md) lists every variable and marks the storable ones
*live* or *restart*.

## Change a setting

**Instance admin → Instance settings → Server settings**: edit a value and save. A set variable shows as
read-only with its value. A *restart* setting shows **Applies after restart**.

Over the API, the body keys are the variable names in lower case without `KET_`:

```sh
curl -X PATCH https://ket.example.com/api/v1/orgs/<org_id>/admin/settings \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"trusted_proxies": ["cloudflare"], "scripts_allow_http": true}'
```

- `null` clears a stored value back to its default.
- A key whose variable is set is refused: change the environment instead.
- The answer lists every setting, as `instance_settings.get` does.

`instance_settings.get` answers one row per setting:

```json
{
  "key": "workerd_procs",
  "env_var": "KET_WORKERD_PROCS",
  "value": 4,
  "default": 1,
  "min": 1,
  "max": null,
  "source": "instance",
  "restart": true
}
```

`source` is `env`, `instance` or `default`. `restart_allowed` at the top says whether **Restart instance** is
available.

## The storable settings

Each name links to its meaning, type and default in the
[environment variable reference](../reference/env-vars.md).

| Area | Live | Restart |
|---|---|---|
| Public URL and MCP | [`public_url`](../reference/env-vars.md#ket_public_url), [`mcp_profile`](../reference/env-vars.md#ket_mcp_profile), [`mcp_public_docs`](../reference/env-vars.md#ket_mcp_public_docs) | |
| Proxies and client IPs | [`trusted_proxies`](../reference/env-vars.md#ket_trusted_proxies), [`client_ip_headers`](../reference/env-vars.md#ket_client_ip_headers), [`proxy_ranges_auto_update`](../reference/env-vars.md#ket_proxy_ranges_auto_update), [`ingest_trusted_proxies`](../reference/env-vars.md#ket_ingest_trusted_proxies) (deprecated name) | |
| Geo | [`geo_headers`](../reference/env-vars.md#ket_geo_headers), [`geo_source`](../reference/env-vars.md#ket_geo_source), [`geo_custom_headers`](../reference/env-vars.md#ket_geo_custom_headers), [`ingest_region_header`](../reference/env-vars.md#ket_ingest_region_header), [`ingest_region_subdivision_header`](../reference/env-vars.md#ket_ingest_region_subdivision_header) | |
| Outbound calls | [`webhooks_allow_private_network`](../reference/env-vars.md#ket_webhooks_allow_private_network), [`exports_allow_private_network`](../reference/env-vars.md#ket_exports_allow_private_network), [`connectors_allow_local_files`](../reference/env-vars.md#ket_connectors_allow_local_files) | |
| Scripts | [`scripts_allow_http`](../reference/env-vars.md#ket_scripts_allow_http), [`esm_url`](../reference/env-vars.md#ket_esm_url) | [`workerd_procs`](../reference/env-vars.md#ket_workerd_procs), [`workerd_memory_max`](../reference/env-vars.md#ket_workerd_memory_max), [`scripts_sandbox_procs`](../reference/env-vars.md#ket_scripts_sandbox_procs), [`scripts_max_inflight`](../reference/env-vars.md#ket_scripts_max_inflight), [`scripts_wal_hook_max_bytes`](../reference/env-vars.md#ket_scripts_wal_hook_max_bytes), [`scripts_wal_hook_max_lag_s`](../reference/env-vars.md#ket_scripts_wal_hook_max_lag_s) |
| Ingest | [`ingest_sync_hook_max_ms`](../reference/env-vars.md#ket_ingest_sync_hook_max_ms), [`ingest_skew_threshold_ms`](../reference/env-vars.md#ket_ingest_skew_threshold_ms), [`forward_stats_days`](../reference/env-vars.md#ket_forward_stats_days) | [`wal_max_bytes`](../reference/env-vars.md#ket_wal_max_bytes), [`forward_max_lag_s`](../reference/env-vars.md#ket_forward_max_lag_s), [`forward_max_lag_bytes`](../reference/env-vars.md#ket_forward_max_lag_bytes), [`forward_pending_bytes`](../reference/env-vars.md#ket_forward_pending_bytes) |
| Crashes | [`crash_spool_retention_s`](../reference/env-vars.md#ket_crash_spool_retention_s), [`crash_spool_max_bytes`](../reference/env-vars.md#ket_crash_spool_max_bytes) | [`symbolizer_threads`](../reference/env-vars.md#ket_symbolizer_threads) |
| Sign-in | [`session_ttl_days`](../reference/env-vars.md#ket_session_ttl_days), [`oauth_refresh_ttl_days`](../reference/env-vars.md#ket_oauth_refresh_ttl_days) | |
| Retention | [`crash_attachment_retention_days`](../reference/env-vars.md#ket_crash_attachment_retention_days), [`debug_artifact_retention_days`](../reference/env-vars.md#ket_debug_artifact_retention_days), [`ai_conversation_retention_days`](../reference/env-vars.md#ket_ai_conversation_retention_days), [`job_history_retention_days`](../reference/env-vars.md#ket_job_history_retention_days), [`webhook_delivery_retention_days`](../reference/env-vars.md#ket_webhook_delivery_retention_days) | |
| Webhooks and imports | [`webhook_disable_after_days`](../reference/env-vars.md#ket_webhook_disable_after_days), [`upload_max_mb`](../reference/env-vars.md#ket_upload_max_mb) | |
| Plugins | | [`plugins_enabled`](../reference/env-vars.md#ket_plugins_enabled) |
| Ket to Ket | [`peering_requests`](../reference/env-vars.md#ket_peering_requests), [`instance_name`](../reference/env-vars.md#ket_instance_name) | |
| Docs for the agent | `docs_mcp`, `docs_public_url`, `docs_auto_refresh`, `docs_bundle_url` | |

Every number has bounds (`min`, `max`): a value outside them is refused with the range. A shorter retention deletes
the older rows at the next run of its job, and they cannot be recovered; a shorter sign-in applies to new sign-ins.

The query limits `KET_QUERY_TIMEOUT_S` and `KET_QUERY_MEMORY_MAX_BYTES` are environment variables only: the database
connections read them before the stored settings are loaded.

The docs settings have [their own page](docs-settings.md).

Stored values are loaded at boot right after the migrations, before the parts that read them start. If the app
database is away at boot, the node starts with the environment and defaults.

## Restart the instance

*Restart* settings apply when their process starts again. **Restart instance** (`instance.restart`) reboots
every node in place about a second after answering: the container keeps running, and the environment and stored
settings are read again. Requests in flight fail and the dashboard is away until the nodes are back.

The button and the Op exist only when `KET_ALLOW_DASHBOARD_RESTART` is true. Unset, it takes the value of
`KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS`, which defaults to false. Without it, restart the container the way
you deployed it.

## The rest of the settings page

| Section | What | Ops |
|---|---|---|
| Analytics database | the backend (ClickHouse, DuckDB or Doris), its version, whether this node reaches it, its capabilities, the SQL dialects, the write freeze | `instance.analytics_info`, `analytics.freeze`, `analytics.unfreeze` |
| Boot configuration | what this node booted with, secrets and URL credentials redacted; reading it is audited | `admin.config` |
| Secrets vault | the key that wraps new secrets, the keyring's keys, how many values each wraps, values on old keys, unreadable values | `vault.status`, `vault.rewrap` |
| Elixir plugins | the loaded plugin apps and their hooks, reload, the plugin files | `plugins.list`, `plugins.reload`, `plugin_files.*` |

**Rotating the secrets key.** Prepend a new key to `KET_ENCRYPTION_KEYS` and restart. Then **Re-encrypt with the
active key** (`vault.rewrap`, also run daily), wait until **Values on old keys** is 0, and drop the old key.
Dropping it earlier makes values unreadable; the vault section counts them.

**The analytics write freeze** holds every analytics write on every node while `ket migrate` copies the data.
Ingest keeps accepting events into the write-ahead log and drains them after the freeze. It survives restarts
until `analytics.unfreeze`. [Moving data with `ket migrate`](../hosting/migrate.md) uses it.

**Plugin files** can be uploaded and edited only when `KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS` is true and
`KET_PLUGINS_DIR` is set. Ket loads compiled apps only: build the plugin, then **Reload**.

## Maintenance mode

`maintenance.set` with `scope: "instance"` answers every public request with `503` and `Retry-After: 60`, except
sign-in, the instance info and the Ops that work in maintenance. This node's job queues pause; backups keep
running. `reason` shows in the dashboard banner.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/maintenance \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"scope": "instance", "on": true, "reason": "Upgrading the database"}'
```

Send `"on": false` to end it. `maintenance.get` shows who set it, why and since when. A restore sets and ends it
on its own. One environment alone: `scope: "env"` with `env_id`.

## Other Instance admin pages

| Page | What | More |
|---|---|---|
| Nodes, Health | version, roles, uptime and memory per node; the cluster; readiness checks with reasons | [Operating Ket](../hosting/operations.md) |
| Alerts | instance alert rules, incidents, routes and quiet hours | [Alerts](alerts.md) |
| Job queues | background jobs per queue and state | [Operating Ket](../hosting/operations.md) |
| Requests | traces of requests that named no environment: sign-in, OAuth, unauthenticated calls | [Request analysis](../guides/request-analysis.md) |
| Network | trusted proxies, CDN presets and how this request reached Ket | [Running behind a reverse proxy](../hosting/reverse-proxy.md) |
| Railway | shown when Ket runs on Railway: connection, services, scale, cluster | [Running Ket on Railway](../hosting/railway.md) |
| Backups | the instance's backup plans, runs and restores | [Backups and restore](../hosting/backups.md) |
