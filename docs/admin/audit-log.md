# Audit log

Ket records every change and every sensitive read in the organization's audit log. You can search it, export
it, prove nobody rewrote it, and stream it to a SIEM or a bucket.

Reading the log needs `audit:read`, which only the org roles `owner` and `admin` grant. The dashboard page is
**Settings → Audit log**.

## What is recorded

- **Every Op that changes something**, from any surface: the dashboard, REST, MCP, the agent, a script, `git`.
  The entry is written in the same transaction as the change, so a change without its entry cannot happen.
- **Sensitive reads**, as `read:<name>`: raw SQL runs, data and DSR exports, secret reveals, presigned object
  downloads, agent reads of personal data, and exports of the audit log itself.
- **Sign-in events** such as an owner's password sign-in past enforced SSO (`auth.sso_bypass`) and the CLI's
  `admin.create`.

Each entry holds:

| Field | What |
|---|---|
| actor | who: a member (`mem_…`), a key (`key_…`), an agent run (`agr_…`) or `system` |
| surface and key | where the call came from and with which key, if any |
| IP and request id | the caller's address and the id that ties the entry to its request trace |
| op and resource | the Op name and what it changed |
| project and environment | where |
| changes | each changed field as `[old, new]`; secret values are redacted |

Calls made through a rotated key are recorded under its rotation family, so one key keeps one identity.

## Search

**Settings → Audit log** filters by actor, Op, resource and time; open an entry for its field changes.

Over the API, `audit.list` takes the same filters, newest first:

```sh
curl "https://ket.example.com/api/v1/orgs/<org_id>/audit?op=flags.*&env=env_01h455vb4pex5vsknk084sn02q&limit=50" \
  -H "Authorization: Bearer ket_pat_…"
```

| Filter | Example |
|---|---|
| `op` | `flags.update`, or a prefix ending in `*`: `flags.*`, `read:*` for every audited read |
| `actor_id`, `actor_kind` | `mem_…`, `key_…`, `agr_…`, `system` |
| `resource_type`, `resource_id` | `flags` (the Op name's first segment), an object id |
| `project`, `env` | `prj_…`, `env_…` |
| `key_id` | everything one key did |
| `request_id` | everything one request did |
| `from`, `to` | ISO times; `from` inclusive, `to` exclusive |

Pass `next` from one page as `after` for the next. [`keys.audit`](../reference/api/keys/keys.audit.md) reads one
key's entries, rotation family included.

## Export

`audit.export` returns the same entries as JSONL (default) or CSV, up to 10,000 per call; pass `next` as `after`
for the rest.

```sh
curl "https://ket.example.com/api/v1/orgs/<org_id>/audit/export?format=csv&from=2026-11-01T00:00:00Z" \
  -H "Authorization: Bearer ket_pat_…" -o audit.csv
```

Exporting also needs `data:export` and is itself audited. CSV cells a spreadsheet would run as a formula start
with `'`.

## Prove it was not rewritten

Every UTC day Ket seals the day's entries into a checkpoint: a SHA-256 chain over the entries in id order, seeded
with the previous day's root. A changed, added or deleted entry breaks the chain.

```sh
curl "https://ket.example.com/api/v1/orgs/<org_id>/audit/verify?from=2026-11-01&to=2026-11-30" \
  -H "Authorization: Bearer ket_pat_…"
```

`audit.verify` recomputes the roots (up to 366 days, default the last 30) and gives each day a status:

| Status | Meaning |
|---|---|
| `ok` | the entries match the checkpoint |
| `mismatch` | an entry was changed, added or deleted after the checkpoint |
| `chain_broken` | a checkpoint was altered or removed |
| `missing` | a past day has entries but no checkpoint |
| `pending` | not sealed yet |

`ok` in the answer is false when any day is neither `ok` nor `pending`.

The check is only as strong as your copy of the roots. `audit.checkpoints` lists each day's entry count and
root; keep them outside Ket, or let an audit sink publish them.

## Stream it out

Audit sinks send the log every minute, in order, and never twice once delivered. Creating, changing and testing
them needs `compliance:admin` (org owner and admin).

| Kind | Sends | Config |
|---|---|---|
| `webhook` | `POST` of JSON batches, signed with the Standard Webhooks HMAC | `url`; `secret` is the signing key |
| `syslog` | RFC 5424 messages | `host`, `port` (514), `protocol` `tcp`, `tls` (default) or `udp`, `facility` 0–23 (13) |
| `s3` | one JSONL object per hour, SigV4 | `url` (bucket URL, path style), `prefix` (`ket-audit`), `region` (`us-east-1`), `access_key_id`; `secret` is the secret access key |

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/audit_sinks \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{
    "kind": "webhook",
    "name": "SIEM",
    "config": {"url": "https://siem.example.com/ket"},
    "secret": "a-long-random-signing-key",
    "publish_checkpoints": true,
    "backfill": true
  }'
```

- `backfill: true` sends the whole existing log first; by default a sink starts from now.
- `publish_checkpoints` also sends each daily root, so the receiver can verify without asking Ket.
- Entries go out as their canonical JSON, so the receiver can recompute the roots itself.
- `audit_sinks.test` sends one probe (a signed `audit.test` POST, a `test` syslog message, or an object under
  `<prefix>/<org>/_ket_probe/`) and reports `ok`, the error and the latency. A failed probe is a successful
  call with `ok: false`.
- `audit_sinks.update` renames, replaces the config, rotates the secret, or pauses (`enabled: false`) and
  resumes; delivery resumes where it stopped. `audit_sinks.list` and `audit_sinks.get` show the delivery state
  (cursor, counts, last error). Secrets are never returned.
- `audit_sinks.delete` stops sending; what the sink already received stays there.

Webhook and S3 targets go through Ket's egress rules, like every outbound call.

## Related

- [Compliance kit](compliance/README.md): the records and templates of an install, and the
  [control mapping](compliance/control-mapping.md) that cites the audit log as evidence.
- [API keys and tokens](keys.md#see-how-a-key-is-used): usage and audit per key.
