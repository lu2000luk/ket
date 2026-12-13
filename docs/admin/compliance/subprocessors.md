<!-- ket: aliases=compliance/subprocessors.md -->
# Subprocessor list

The Ket project is not your subprocessor: it never receives data. Your subprocessors are the third parties your
install sends data to, and Ket generates that list from its own configuration so it cannot drift.

## Generate it

```sh
curl -H "Authorization: Bearer $KET_PAT" https://ket.example.com/api/v1/orgs/<org>/compliance/subprocessors
```

Op `compliance.subprocessors` (`compliance:read`) returns `items` (JSON) and `markdown` (a page for your notice or
your DPA's subprocessor annex). The evidence pack includes both (`subprocessors.json`, `subprocessors.md`).

Each entry has a category, name, host (never a credential or URL path), region when configured, purpose, the
personal data that reaches it, where it is configured (the org, a project or an environment) and how many
configured items it merges. Entries are read from:

| Category | Source |
|---|---|
| `infrastructure` | app database, ClickHouse and Valkey hosts (`KET_APP_DB_URL`, `KET_CH_URL`, `KET_VALKEY_URL`), object storage (`KET_STORAGE_URL`) |
| `key_management` | the KMS of `KET_KMS_URI` |
| `ai_provider` | live AI providers of the org and its projects (region from `settings.region`) |
| `ai_search` | web search providers of the AI `web` plugin |
| `webhook` | outbound webhook endpoints |
| `export_destination` | scheduled export destinations |
| `audit_sink` | audit log sinks (webhook, syslog, S3) |

Review the result: hosts you run yourself are infrastructure, not subprocessors. Add what Ket cannot see: your
hosting provider, your backup storage, your e-mail provider, support tools.

## Template

| Subprocessor | Service | Location | Personal data | Safeguard |
|---|---|---|---|---|
| _hosting provider_ | servers, managed databases, object storage | _region_ | all data processed by Ket | _DPA, SCC_ |
| _AI provider_ | AI model inference | _region_ | prompts, completions | _DPA, SCC, no-training terms_ |
| _..._ | | | | |

Last reviewed: _date_ by _name_.
