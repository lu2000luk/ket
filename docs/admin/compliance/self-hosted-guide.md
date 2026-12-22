<!-- ket: aliases=compliance/self-hosted-guide.md -->
# Self-hosted compliance guide

Last reviewed: 2026-11-24. Not legal advice.

## Roles

- **You are the controller** for the end users of the apps that send data to your install: you decide what is
  collected and why, and you answer their requests.
- **You are a processor** when you run Ket for your own business customers (an agency, a platform). Sign a DPA
  with each of them: start from [dpa-template.md](dpa-template.md).
- **The Ket project is neither.** It ships software; it never receives your data, offers no hosted service, and
  has no DPA, SCC or subprocessor role. List it in your vendor records as open-source software (AGPL-3.0), not as
  a processor.
- **Your subprocessors** are the third parties you configure: hosting, managed databases, object storage, a KMS,
  AI providers, search providers, webhook and export targets, audit sinks. Generate the list from the install
  (Op `compliance.subprocessors`, [subprocessors.md](subprocessors.md)).

## No support window

Ket has no formal support or security-patch policy (OD-80): fixes ship when they ship. Record this in your
vendor and patch-management evidence, watch the repository for releases, and record each upgrade decision. The
evidence pack's `version.json` states the installed version.

## Requests from data subjects

People can ask for their data, its deletion or an opt-out on a [data request form](../../guides/data-request-form.md).
Ket checks who asks, sets the deadline of their jurisdiction and warns you before it passes (`dsr.overdue`). Requests that
reach you another way go in with `dsr.create`. Keep these up to date:

- the form's jurisdictions and deadlines, compared with the laws that apply to you;
- property definitions tagged `special` or `sensitive`: a request to limit sensitive data acts on those only;
- somebody who reads `dsr_submissions.list`: erasures and corrections wait for a member by default.

## Data residency checklist

Everything runs where you deploy it; one install is one region. Multi-region means several independent
installs. Check each item and record its location:

| Component | Where it is set | Location |
|---|---|---|
| ClickHouse (events, sessions, crashes, AI logs) | `KET_CH_URL` | |
| App database (config, people, feedback, DSR records) | `KET_APP_DB_URL` | |
| Object storage (attachments, dumps, exports, AI bodies) | `KET_STORAGE_URL` | |
| Backups of all three, and their copies | your backup tooling | |
| Valkey, if configured | `KET_VALKEY_URL` | |
| KMS, if configured | `KET_KMS_URI` | |
| AI providers (`ai_providers.settings.region`) | dashboard / `ai_providers.*` Ops | |
| Search providers, webhook endpoints, export destinations, audit sinks | dashboard / Ops | |
| Crash alert channels (PagerDuty, Teams), when configured | crash alert settings | |
| GeoIP database download (no personal data sent) | `KET_GEOIP_*` | |

The AI proxy is the one path where personal data leaves the install by default: review which providers serve
which environments, and their regions, before enabling AI features for EU users.

## Backups and erasure

Backups cannot be edited, so an erased person can come back with a restore. After **every** restore:

1. Note the time the backup was taken.
2. Call `POST /api/v1/environments/<env>/compliance/reapply-erasures` with `since` set to that time (Op
   `compliance.reapply_erasures`) for each environment, before the install takes traffic again.
3. Follow the requests with `dsr.list` until they are complete; keep the output as restore-drill evidence.

Keep backups no longer than your retention policy plus the time you need for a restore. Store the encryption keys
outside the backup set: a database backup is useless without them, and a backup that holds its own keys is not
encrypted.

## Encryption and keys

- Set `KET_ENCRYPTION_KEYS` (a keyring, first key active) or `KET_KMS_URI` (AWS KMS, GCP KMS, Vault Transit).
  Without either, objects are stored in the clear with a warning.
- Personal-data objects are sealed with a per-environment data key; secrets are vault envelopes. Deleting an
  environment destroys its data keys (crypto-shredding), which makes its objects unreadable in backups too.
- Rotate the keyring as described in [Operating Ket](../../hosting/operations.md); `vault.status` and
  `env_data_keys.list` are the inventory, also in the evidence pack's `encryption.json`.
- Enable encryption at rest for ClickHouse (an encrypted disk) or the volume, and for the app database (managed
  databases usually do this by default; for libSQL files, encrypt the volume).
- Terminate TLS on every public listener (Bandit or your ingress) and require TLS to the app database.

## Which stores can hold special-category data or PHI

Ket does not detect special-category data (GDPR Art 9) and must not be sent it: filter it out in the app or in
an `events.transform` hook script. If you have HIPAA obligations, assume
PHI can reach: event properties (ClickHouse), crash messages and attachments (ClickHouse, object storage),
feedback text and screenshots (app DB, object storage), AI prompts and completions (ClickHouse, object storage)
and session replay. Use your own BAA chain with your hosting and AI providers.

## Children

Ket cannot determine age. Children's mode (06 §5.11: `audience: child_directed`, per-user `setChildMode`) is not
built yet; until it is, do not send data about children to an install without your own controls: deny the
`marketing`, `personalization`, `replay` and `ai_logging` purposes for child users in the SDK, shorten retention,
and cover the COPPA notice duties for persistent identifiers used for internal operations.

## Audits

Use [control-mapping.md](control-mapping.md) to cite Ket's controls, and download the evidence pack for the audit
period (Op `compliance.evidence_export`, `days` up to 366). Verify the audit log chain with `audit.verify` for the
same period and keep the result with the pack.
