# App API conventions

Everything you can do in the dashboard is an Op, and every Op is a REST call under `/api/v1`, an MCP tool and,
where it makes sense, a script call. This page covers what all REST calls share: credentials, URLs, inputs, paging,
retries, limits and errors. Each Op's own fields are on its page in the [REST reference](api/README.md).

```sh
curl "$KET_URL/api/v1/environments/$ENV/flags?limit=20" \
  -H "Authorization: Bearer $KET_TOKEN"
```

```json
{"flags": [{"key": "new-checkout", "enabled": true, "...": "..."}], "next": "eyJrIjoibmV3LWNoZWNrb3V0In0", "total": 42}
```

## Credentials

Send a key or token as `Authorization: Bearer <token>`. Tokens look like `ket_<kind>_<random>`; the kind says what
the token can do.

| Token | Made with | Acts as | Reaches `/api/v1` |
|---|---|---|---|
| `ket_sk_…` secret key | API keys page, [`keys.create`](api/keys/keys.create.md) | its environment and project | yes |
| `ket_pat_…` personal access token | Account → Access tokens | you, within the token's scopes and grants | yes |
| `ket_sat_…` service account token | API keys page | its grants only | yes |
| `ket_pk_…` public key | API keys page | nothing on `/api/v1`; it sends events, reads client flags | no (edge routes only) |
| `ket_vk_…` virtual AI key | [`ai_virtual_keys.create`](api/ai/ai_virtual_keys.create.md) | the AI proxy (`/ai/v1`) only | no |

A secret key holds every project and environment permission of its environment except `keys:*`, and never org-level ones such as
`members:manage` or `instance:admin`. A personal token holds what you hold, narrowed by its scopes. Scopes and
grants are explained in [permissions](permissions.md).

The dashboard calls the same API with its `ket_session` cookie instead of a header. Cookie calls must also send
`x-ket-csrf` on every non-GET request.

## URLs

Every Op has one method and path. Paths name the scope the Op works in:

| Scope | Path starts with | Examples |
|---|---|---|
| Organization | `/api/v1/orgs/{org_id}/…` | members, SSO, instance settings, org-wide AI providers |
| Project | `/api/v1/projects/{project_id}/…` | flag definitions, cohorts, insights, prompts, scripts |
| Environment | `/api/v1/environments/{env_id}/…` | flag targeting, events, experiments, AI keys and budgets |

Ids are prefixed: `org_…`, `prj_…`, `env_…`, `usr_…`, `flg_…`. The prefix says what the id points at; an id of
the wrong kind answers `invalid_id` or `not_found`. `GET /api/v1/me` returns your orgs, their projects and environments with
your role in each, which is the quickest way to find the ids.

`GET /api/v1/openapi.json` is the OpenAPI document of every Op (public, cacheable with `ETag`). `GET /api/v1/ops`
lists every Op with its permission, scope, risk and confirmation rule, for building menus or checking access.

## Inputs

- `GET` and `DELETE` take path parameters and the query string. Arrays and objects in the query string may be JSON
  (`?tags=["a","b"]`); arrays may also be comma-separated (`?tags=a,b`). Numbers and booleans are cast by the Op's
  schema.
- `POST`, `PUT` and `PATCH` take path parameters and a JSON object body, at most 8 MiB.
- Unknown fields are refused. An invalid input answers `invalid_input` with one entry per problem:
  `{"details": {"errors": [{"path": "/rules/0/expr", "message": "..."}]}}`.
- `PATCH` keeps the fields you leave out. A list you send replaces the stored list.

## Paging

List Ops take `limit` (1 to 200, default 50) and `after`, and return `next`. Pass `next` as `after` to get the
following page; `next` is `null` on the last page.

```sh
next=""
while :; do
  page=$(curl -s "$KET_URL/api/v1/projects/$PROJECT/cohorts?limit=200${next:+&after=$next}" \
    -H "Authorization: Bearer $KET_TOKEN")
  echo "$page" | jq -c '.cohorts[]'
  next=$(echo "$page" | jq -r '.next // empty')
  [ -z "$next" ] && break
done
```

Cursors point at the last row seen, so rows added or deleted while you page do not repeat or shift later pages.
Searchable lists also take `q`, a case-insensitive substring. Some lists also return `total`.

## Retries and idempotency

Send `Idempotency-Key` (1 to 255 printable ASCII characters, for example a UUID) on a write you may retry:

```sh
curl -X POST "$KET_URL/api/v1/projects/$PROJECT/flags" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
  -H "Idempotency-Key: 3f1c7a52-6a7e-4d4b-9a51-0d4f0b2e6c11" \
  -d '{"key": "new-checkout", "name": "New checkout", "value_type": "boolean"}'
```

- The first request runs. Its answer is kept for 24 hours.
- A retry with the same key and the same request (method, path, query and body) gets the kept answer, with the
  header `idempotent-replayed: true`. Nothing runs twice.
- The same key with a different request is a `conflict`. So is a retry while the first request is still running
  (wait `retry-after` seconds).
- Answers that say "try again" are not kept, so a retry runs for real: 5xx, `408`, `423`, `429` and any answer
  with `retry-after`.
- An Op whose answer holds a secret (a new key, a revealed secret) keeps no copy: a retry is a `conflict`.
- Keys belong to the credential that sent them. Two tokens never see each other's answers.

Ops marked *idempotent* on their page are safe to repeat without a key.

## Batches

`POST /api/v1/batch` runs up to 50 Ops in one request:

```sh
curl -X POST "$KET_URL/api/v1/batch" -H "Authorization: Bearer $KET_TOKEN" \
  -H "Content-Type: application/json" -d '{"ops": [
    {"name": "flags.get", "input": {"env_id": "env_…", "key": "new-checkout"}},
    {"name": "flags.toggle", "input": {"env_id": "env_…", "key": "new-checkout", "enabled": false}}
  ]}'
```

```json
{"results": [{"ok": true, "output": {"key": "new-checkout", "...": "..."}},
             {"ok": false, "error": {"code": "forbidden", "status": 403, "...": "..."}}]}
```

Each call is checked, audited and counted against the rate limit on its own. A batch is not a transaction: an
error in one call does not undo the others. Results come back in order. Streaming Ops are refused inside a batch.

## Rate limits

Each credential gets 10 requests a second with bursts up to 100. Every answer carries `ratelimit-limit`,
`ratelimit-remaining` and `ratelimit-reset`. Over the limit Ket answers `429 rate_limited` with `retry-after`.
A batch spends one token per call.

Ingest (`/i/v1`) and the AI proxy (`/ai/v1`) have their own limits: per key in the ingest settings, and AI
rate limits per environment, key or user.

## Request ids and tracing

Every answer, errors included, carries `ket-request-id: req_…` and `x-request-id`. Send your own `x-request-id`
(1 to 128 characters of `A-Za-z0-9._:-`) and Ket echoes it. Error bodies carry the same id as `request_id`, and so
do Ket's logs and audit entries: quote it when you report a problem. A W3C `traceparent` header is adopted, so
Ket's trace of the request joins your own. See [request analysis](../guides/request-analysis.md).

## Errors

Errors are `application/problem+json` with a stable `code`:

```json
{"type": "urn:ket:error:not_found", "title": "flag not found", "status": 404, "code": "not_found",
 "request_id": "req_01jfz3k6q8w2c9y5n7v4t0m1ab", "details": {}}
```

Branch on `code`, not on `title` or the status. The [errors reference](errors.md) lists every code, when it
happens and what to do.

## Confirmations, approvals and fresh sign-in

Some changes need more than a permission:

| Answer | When | What to do |
|---|---|---|
| `409 approval_required` | The environment requires a second member's approval for this permission (protected production) | The change waits as an approval request (`details.approval_request`); another member approves it |
| `409 confirmation_required` | An agent or MCP client called a risky Op that needs a human | A person confirms it in the dashboard or the client |
| `403 reauth_required` | A dashboard session called a sensitive Op (`keys.create`, `secrets.reveal`, …) without a recent sign-in | Sign in again, then retry; API tokens are never asked |

Ops with a *dry run* take `dry_run: true` and return what would change without changing it. Dry runs never wait
for approval.

## Deprecations

A deprecated Op still works and answers with `Deprecation`, `Sunset` and `Link` headers. Ket also notes the last
deprecated call on the key that made it, so the API keys page shows which keys still use one.

## Streams and long queries

- `events.tail` and a few other read Ops stream Server-Sent Events when you send `Accept: text/event-stream`.
- Long queries ([`insights.query`](api/insights/insights.query.md), [`sql.query`](api/insights/sql.query.md))
  take `async: true` and `wait_ms`: an unfinished query answers `202` with a `query_id` to poll and cancel.

## The same Ops elsewhere

| Surface | How an Op appears |
|---|---|
| MCP (`/mcp`) | a tool named after the Op with `_` for `.`: `flags.list` is `flags_list` ([MCP reference](mcp/README.md)) |
| Scripts | the script API's globals call Ops for you, with the script's own capabilities ([script API](scripts/README.md)) |
| The Ket agent | the same tools, with approval cards for risky changes |
| `@ket/api` (`packages/api-client`) | a typed TypeScript client: `api.op("flags.get", {...})`, with request ids, paging, batches and typed errors |
