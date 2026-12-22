# Ket to Ket

One Ket instance can share data and Ops with another: a partner reads some of your events, a head office reads
its subsidiaries, a staging instance calls the flags of production. The instance that gives access is the
**sharing** side, the one that uses it the **connecting** side. An instance can be both, with any number of peers.

Nothing is copied when you connect. The sharing side decides what the other one may read and call, and can end it
at any time.

```sh
# on the sharing instance: read-only events and flags of one project
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/ket_shares \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"name": "partner", "projects": ["prj_…"], "data_kinds": ["events", "flags"]}'
```

The answer holds the share key (`ket_shr_…`) once.

## Connect with a key or with a code

| | Share key | Pairing code |
|---|---|---|
| Who starts | the sharing side | the connecting side |
| What travels between the admins | the key, a secret | a 12-character code, not a secret |
| Good for | automation, one admin of both | two companies |

### With a share key

1. On the sharing instance, create the share (above) and copy the key.
2. On the connecting instance, create an integration of kind `ket` with the address and the key:

```sh
curl -X POST https://local.example.com/api/v1/orgs/<org_id>/integrations \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{
    "kind": "ket", "name": "partner", "env_id": "env_…",
    "config": {"url": "https://ket.example.com"},
    "credentials": {"share_key": "ket_shr_…"}
  }'
```

### With a pairing code

1. On the sharing instance, an instance admin opens the door for 30 minutes:

   ```sh
   curl -X PATCH https://ket.example.com/api/v1/orgs/<org_id>/admin/peering \
     -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
     -d '{"requests": "window"}'
   ```

2. On the connecting instance, ask. `projects` and `envs` are names (slugs) or ids of the other side:

   ```sh
   curl -X POST https://local.example.com/api/v1/environments/<env_id>/ket_peers/pair \
     -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
     -d '{
       "remote_url": "https://ket.example.com", "name": "partner",
       "requested": {"projects": ["shop"], "envs": ["production"], "data_kinds": ["events", "flags"]}
     }'
   ```

   The answer has a code such as `KET-7F3K-9QXT-2M8D`. Read it to the other admin, by phone or chat.

3. On the sharing instance, find the request by its code, compare it, and approve it, or less than it:

   ```sh
   curl "https://ket.example.com/api/v1/orgs/<org_id>/peering/requests?code=KET-7F3K-9QXT-2M8D" \
     -H "Authorization: Bearer ket_pat_…"
   curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/peering/requests/<kpr_id>/approve \
     -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
     -d '{"data_kinds": ["events"]}'
   ```

4. Within seconds the integration `partner` appears on the connecting instance. `ket_peers.pair_status` shows how a
   pairing stands.

The code proves that the request you approve is the one the other admin made: it is computed from the request's
own encryption key, so a request somebody else filed, or changed on the way, has another code. The share key
travels encrypted for that one request. Reject a request whose code nobody can read to you.

An approval can only narrow what was asked. To give more, approve and then change the share. Requests end after
24 hours; so does an approval nobody picked up, with its share.

## What a share allows

| Field | Meaning | Default |
|---|---|---|
| `projects`, `envs` | ids, or `"*"` for every current and future one | `"*"` |
| `data_kinds` | `events`, `users`, `sessions`, `traces`, `logs`, `metrics`, `request_traces`, `ai_requests`, `crashes`, `feedback`, `insights`, `flags`, `cohorts`, `computed` | none |
| `row_filters` | per data kind, a [KEX](../reference/kex.md) expression: only matching rows are shared | none |
| `mode` | `read` or `read_write` | `read` |
| `ops` | Op names or patterns (`flags.*`) the peer may call; `null` means the read Ops of the data kinds | `null` |
| `allow_destructive` | also Ops that need a confirmation; the peer calls them without one | `false` |
| `push` | what the peer may send to you, and into which environment | nothing |
| `pii` | `masked` hides the values of properties tagged as PII, `raw` shows them | `masked` |
| `sql` | read-only SQL. A query can name any table, so it also needs every data kind that has rows | on with events or traces |
| `limits` | `requests_per_min` 600, `concurrent_queries` 4 (per node), `export_rows_per_min` 1,000,000, `push_events_per_s` 5,000 | |
| `ip_allow` | addresses (CIDR) the peer calls from | any |
| `expires_at` | when the share ends | never |

Some things are never shared, whatever `ops` says: members, keys, secrets, the audit log, instance settings,
compliance, approvals and every Op that needs an admin permission. `ket_shares.get` lists the Ops a share allows
right now in `allowed_ops`; a pattern that would allow nothing is refused when you save it.

Row filters read the event as `event.name` and `props.<key>`, and any column of the kind's table as
`row.<column>`:

```json
{
  "events": "event.name in [\"signup\", \"purchase\"] && props.region == \"eu\"",
  "logs": "row.service_name == \"checkout\""
}
```

A filtered kind is not readable through Ops yet, because an Op would also show the rows the filter hides: the
call answers `forbidden` with `details.reason` `row_filter`. This holds for everything computed over the kind too:
insights, cohorts and computed values, experiment results, message statistics, alert previews.

Those Ops of other features need the data kinds they read, and a pattern in `ops` that names them. For example
`experiments.results` needs `events` and `users` in `data_kinds` and `experiments.*` in `ops`. Ops that can read
anything (`product_metrics.preview`, `script_logs.query`, `alert_rules.test`) need every data kind.

## Change, rotate, revoke

- `ket_shares.update` changes the share. The peer's next call follows the new rules, on every node within a
  second.
- `ket_shares.rotate_key` returns a new key. The old one works for another day, or `grace_s` seconds (at most 30
  days, [`KET_PEERING_MAX_GRACE_DAYS`](../reference/env-vars.md#ket_peering_max_grace_days)). Pass `0` when the key leaked.
- `ket_shares.revoke` ends the share and its keys on every node within a second. An open stream (`events.tail`,
  `live_metrics.stream`) ends at its next check, within 25 seconds. Data the peer already copied stays with it.
- `ket_shares.usage` shows its calls per hour and per Op. Each call, reads and refused ones too, is in the
  [audit log](../admin/audit-log.md) with actor kind `peer`, the share's `ksh_` id and the peer's instance id.

These Ops need `shares:read` or `shares:admin`, which org owners and admins have.

## The handshake

The connecting instance says hello when it connects, every hour, and after an error (`ket_peers.handshake` does it
now). It learns the other side's version, data kinds, limits, environments and Ops; `ket_peers.ops` shows the
result.

- **Identity.** Each side remembers the other's instance id. When another instance answers at the address, or uses
  the key, calls stop with `peer_identity_changed`. After a planned move or reinstall, an admin confirms the new
  one: `ket_peers.handshake` with `"confirm_instance_id": "<seen_instance_id>"` on the connecting side, `ket_shares.update` with
  `"reset_peer": true` on the sharing side.
- **Versions.** The two instances may run different Ket versions. A call sends only the fields the other side
  knows. When an Op changed so much that the input no longer fits, the answer is `invalid_input` with
  `details.reason` `peer_schema_mismatch` and the paths in `details.fields`. A sharing instance too new for the
  caller answers `426 peer_upgrade_required`: upgrade the connecting instance.
- **Newer data formats.** When the sharing side stores a data kind in a format this Ket cannot read yet, that kind
  is listed in `kinds_unsupported` and the integration shows as degraded; the other kinds keep working.

## Settings

Instance admins set who may ask for a pairing with `peering_settings.update`, or with
[`KET_PEERING_REQUESTS`](../reference/env-vars.md#ket_peering_requests): `off` (default), `window` or `on`. While
it is open, anyone who reaches your instance can file a request; at most 10 an hour per address and 50 waiting in
total. Only members with `shares:admin` see them, and a request alone shares nothing.

[`KET_INSTANCE_NAME`](../reference/env-vars.md#ket_instance_name) is the name the other admin sees; without it, the
host of your public URL. The connecting side needs a [public URL](../reference/env-vars.md#ket_public_url) to ask
for a pairing. Timings and limits are the other `KET_PEERING_*` [variables](../reference/env-vars.md).

The connecting instance calls the sharing one over HTTPS; the sharing one never calls back. Addresses in a private
network are allowed, also over plain `http`; loopback and cloud metadata addresses are not. For `http` to any other
address, such as a public name inside a VPN, set
[`KET_PEERING_ALLOW_HTTP`](../reference/env-vars.md#ket_peering_allow_http): the share key is in every request.

## When it does not work

| What you see | Why | Fix |
|---|---|---|
| `requests_off` | the other instance takes no pairing requests | its instance admin opens a window |
| `unauthenticated` | the key is wrong, rotated, revoked or expired, or the caller's address is not in `ip_allow` | create a new key, or check the share |
| `handshake_required` | the key was used before the first hello | connect through a `ket` integration, or call `GET /api/v1/peering/hello` first |
| `forbidden` with `reason` | the share does not allow the call: `mode`, `data_kinds`, `ops`, `allow_destructive`, `sql`, `row_filter` or `scope` (project or environment) | the sharing admin changes that field with `ket_shares.update` |
| `code_mismatch` | something between the two instances changed the request | check the address and proxies; do not approve |
| `too_large` | the other instance answered more than this one reads | raise the `KET_PEERING_MAX_…` variable the message names |
| `rate_limited` | the share's own limit | raise `limits`, or call less |
