<!-- ket: aliases=compliance/security-overview.md -->
# Security overview

How an install of Ket protects the data it holds, for security questionnaires and vendor reviews of the service
you build on it. Last reviewed: 2026-11-24. The authoritative list of controls, with their status, is
[control-mapping.md](control-mapping.md).

## Architecture

One Elixir server (roles `edge`, `api`, `query`, `jobs`, `scripts`, `state`) with ClickHouse for analytics data,
an app database (Postgres or libSQL) for configuration and records, object storage for files and workerd for
scripts. Everything runs in your infrastructure; nothing is sent to the Ket project.

## Access control

- Members sign in with e-mail and an Argon2id password; TOTP 2FA, enforceable per organisation.
- Roles per organisation and per project (owner, admin, member, viewer, project_admin, developer, analyst);
  compliance administration and the audit log are organisation-level permissions.
- API keys: publishable (`ket_pk_`, ingest only), secret (`ket_sk_`), personal (`ket_pat_`, at most 1 year),
  service accounts, MCP and agent keys with short lifetimes. Keys can be limited by grants, environments, IP
  ranges and surfaces. Only a SHA-256 digest of a key is stored.
- Production changes can require a second member's approval.

## Network

- Separate listeners: public edge/app traffic and an admin port (health, metrics, config dump) that answers
  loopback only.
- Every outbound request to a configured or user-supplied URL (webhooks, exports, AI providers, alert sinks,
  scripts) goes through an SSRF guard that refuses private and link-local addresses unless explicitly allowed.
- TLS on public listeners (Bandit or your ingress). TLS to the app database, ClickHouse and object storage
  follows the URLs you configure (`sslmode=require`, `https://`); Ket does not enforce it, so set them yourself.

## Data protection

- Secrets are vault envelopes under a keyring or KMS key-encryption key. Personal-data objects (attachments,
  crash dumps, feedback media, exports, AI bodies) are sealed per environment with AES-256-GCM in a chunked
  stream format; deleting an environment destroys its keys.
- Consent is enforced at the edge before anything is written; the Global Privacy Control signal is honoured.
- Secrets in event properties are redacted at ingest; reads of personal data are masked without `pii:read`.
- Retention per data kind and environment, enforced by TTLs and daily purge jobs.
- Data subject requests (access, erasure) across every store, with deadlines, completion reports and edge
  suppression of erased people.

## Logging and monitoring

- Every change made through the API, the dashboard, scripts, MCP or agents is an Op and writes an audit row;
  sensitive reads (exports, attachment views, PII reveals, raw SQL) are audited too.
- Daily hash-chain checkpoints of the audit log (`audit.verify`); streaming to a SIEM over webhook, syslog or S3.
- Prometheus metrics and health endpoints per role.

## Development and patching

- Open source (AGPL-3.0); dependencies are pinned to exact versions; CI runs tests, lint and static security
  analysis (Sobelow).
- There is no support or patch SLA from the Ket project (OD-80): you decide when to upgrade.

## Your responsibilities

Hosting and network security, backups and restore drills (with `compliance.reapply_erasures`), key custody,
member onboarding and offboarding, access reviews, incident response, and the contracts with your own
subprocessors.
