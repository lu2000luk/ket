# API keys and tokens

Every program that talks to Ket uses a key or a token: SDKs, backends, CI, the `ket` CLI, `git push`, MCP
clients. This page lists the kinds, then shows how to create, restrict, rotate, inspect and revoke them.

```sh
# a call with a token: any Op of the app API
curl https://ket.example.com/api/v1/me -H "Authorization: Bearer ket_pat_…"
```

## Kinds

| Kind | Prefix | Belongs to | Use it for | Expiry |
|---|---|---|---|---|
| Public key | `ket_pk_` | one environment | browser and mobile SDKs: events, client-safe flags, feedback, surveys | optional |
| Secret key | `ket_sk_` | one environment | server SDKs and backends; every Op of its environment and project that is not org-level | optional |
| Personal token | `ket_pat_` | a member | the `ket` CLI, scripts, CI run by a person, MCP clients, `git` | required, at most 1 year |
| Service account | `ket_sat_` | the organization | CI deploys, `git push`, bots, MCP clients | optional |
| AI virtual key | `ket_vk_` | one environment | the AI proxy only, with a model allowlist and a budget | optional |
| MCP tokens | `ket_mcp_`, `ket_mcr_` | a member's OAuth grant | MCP clients that signed in through the consent screen | 1 hour; refresh `KET_OAUTH_REFRESH_TTL_DAYS` (30 days) |
| Agent run token | `ket_agt_` | one agent run | made by Ket for the agent | the run, at most 2 hours |
| Monitor token | `ket_krm_` | one resource monitor | the KRM agent | optional |
| Share key | `ket_shr_` | one Ket share | another Ket instance | the share's |

A token is shown once, when it is made. Ket stores only its SHA-256 hash and its first 12 characters
(`display_prefix`), which is what the dashboard and `keys.list` show. A token carries a checksum, so SDKs and
secret scanners can tell a typo from a real key without asking the server.

- A **secret key** never calls org-level Ops (members, SSO, instance settings, the audit log) and never manages
  keys, so a leaked one cannot mint a successor.
- A **personal token** acts as its member: the member's current roles, narrowed by the token's grants. Remove
  the member and the token stops.
- A **service account** has no roles. Its grants are its whole authority, so it needs at least one.
- **Public keys** are meant to ship in apps. They reach the edge endpoints only, never an Op.

AI virtual keys are made on the AI keys page of an environment (`ai_virtual_keys.create`), MCP tokens by the
[MCP sign-in](mcp.md#signing-in) and monitor tokens from the Nodes page, share keys with their share ([Ket to Ket](../guides/ket-to-ket.md)). The rest of this page covers the other
four kinds.

## Create a key

| Kind | Where | Who |
|---|---|---|
| Secret and public keys | **Settings → API keys → New API key**, choose the environment | members with `keys:write` (org owner and admin, `project_admin`) |
| Service account | **Settings → API keys → New API key** | members with `keys:write` |
| Personal token | **Account → Access tokens → New token** | any member, for itself |

Over the API, `keys.create` makes all four. A CI token that may only deploy the checkout scripts of one
environment, from one network:

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/keys \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{
    "kind": "sat",
    "name": "ci deploys",
    "grants": [
      {"perm": "scripts:deploy", "envs": ["env_01h455vb4pex5vsknk084sn02q"], "match": {"script": "checkout-*"}}
    ],
    "ip_allow": ["203.0.113.0/24"],
    "surfaces": ["rest", "git"],
    "expires_at": "2027-06-01T00:00:00Z"
  }'
```

The answer holds the token once, in `token`. Store it in your CI's secret store; the `ket` CLI reads it from
`KET_TOKEN`.

A secret key of one environment:

```json
{ "kind": "sk", "name": "checkout backend", "env_id": "env_01h455vb4pex5vsknk084sn02q" }
```

`keys.create` and `keys.rotate` work over REST only: a token never passes through a model.

### You cannot grant more than you hold

The creator must hold every permission it grants, on every place the grant names. Grants of members, instance
and audit permissions need an org owner. A member whose own token is restricted by grants must give grants to
the keys it makes.

If the creator later loses a role, the key keeps working. `keys.list` then shows `exceeds_creator: true`, and
the API keys page marks it **Exceeds its creator**. Review such keys and narrow or revoke them.

## Restrict a key

Four restrictions apply to personal tokens, service accounts and secret keys.

**Grants.** What the key may do, where, and for which names. Up to 50 per key.

| Field | Values |
|---|---|
| `perm` or `role` | a permission such as `flags:write` or `flags:*`, or a role such as `developer` |
| `envs` or `projects` | a list of `env_…` or `prj_…` ids, or `"*"` for every project of the org |
| `match` (optional) | `flag`, `script`, `branch`, `insight` or `dashboard`, each a pattern or a list of up to 20; `*` is the only wildcard |

```json
[
  { "role": "developer", "projects": ["prj_01h455vb4pex5vsknk084sn02q"] },
  { "perm": "flags:write", "envs": ["env_01h455vb4pex5vsknk084sn02q"], "match": { "flag": ["checkout-*", "beta"] } },
  { "perm": "analytics:read", "projects": "*" }
]
```

A grant with `match` covers only calls that name something: a list Op returns only the matching items, and an
Op without a name is refused. A secret key without grants keeps its environment's full access; a personal token
without grants acts as its member.

**IP allowlist** (`ip_allow`). CIDRs or single addresses, up to 100; empty allows any address. Ket reads the
caller's address with the trusted proxy rules, so set those first behind a proxy or CDN
([Running behind a reverse proxy](../hosting/reverse-proxy.md)). A caller whose address cannot be read is refused
when the list is not empty.

**Surfaces** (`surfaces`). Where the key works:

| Surface | What |
|---|---|
| `rest` | the app API under `/api/v1` |
| `mcp` | `/mcp`; a key with grants also needs one covering `mcp:connect` |
| `git` | `git clone` and `git push` over HTTPS, with the token as the password |
| `sdk` | the edge endpoints a secret key uses from a server SDK |
| `obs` | the Tempo, Jaeger, Loki, Prometheus and Elasticsearch-compatible query APIs under `/obs/v1` |

New keys get all five.

**Expiry** (`expires_at`). Required for personal tokens (at most a year). Optional for the others: the
dashboard suggests 90 days, and **Never** keeps a key working until it is revoked.

### Narrow a key later

`keys.update` changes the name, description, IP allowlist, surfaces and grants. Grants can only shrink: each new
grant must lie inside an existing one. To widen a key, create a new one. Changes reach every node within about a
second.

## Check what a key can do

`keys.check` runs the real permission check for one Op without calling it. The dashboard has the same form as
**Check** on a key.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/keys/<key_id>/check \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"op": "flags.update", "target_env_id": "env_01h455vb4pex5vsknk084sn02q", "name": "checkout-v2"}'
```

```json
{ "allowed": false, "permission": "flags:write", "reason": "the key's grants or kind do not cover flags:write here" }
```

Add `surface` and `ip` to test the other restrictions. For a personal token it uses the member's roles as they
are now.

## Rotate a key

Rotation issues a new token with the same grants, restrictions and expiry. The old token keeps working for a
grace period, then expires, so you can deploy the new one without downtime.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/keys/<key_id>/rotate \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"grace_s": 604800}'
```

- `grace_s` defaults to one day (86400) and is at most 30 days. The dashboard offers none, 1 hour, 1 day, 7 days
  and 30 days.
- The new key joins the old one's **rotation family**. Usage and audit can be read for the whole family.
- Rotating needs the right to issue the key's grants. A personal token is rotated only by its member or an
  org owner.
- Public, secret, service account and personal keys can be rotated.

## Revoke a key

```sh
curl -X DELETE https://ket.example.com/api/v1/orgs/<org_id>/keys/<key_id> \
  -H "Authorization: Bearer ket_pat_…"
```

A revoked key stops on every node within about a second and never works again. Revoking cannot be undone. A
member revokes its own personal tokens at **Account → Access tokens**.

If a token leaked: revoke it, then read its audit (below) to see what it did.

## See how a key is used

**Usage** on a key, or `keys.usage`: calls per hour and per Op, and rows per Op, surface and IP with error
counts and the last call. The window is 7 days by default and at most 90. Every Op call counts, allowed or not;
`git` and edge requests count under their surface. Public keys keep no IPs. Counts reach the database within
about a minute.

**Audit** on a key, or `keys.audit`: every audited Op the key called, with surface, IP and request id, and every
change made to the key itself (create, update, rotate, revoke).

`keys.list` shows each key's last use and address. A key that called a deprecated Op shows it, so you know
which client to update.

## Keys in the API

| Op | What |
|---|---|
| [`keys.list`](../reference/api/keys/keys.list.md) | the org's keys, metadata only; filter by `kind`, `member_id`, `env_id` |
| [`keys.get`](../reference/api/keys/keys.get.md) | one key |
| [`keys.create`](../reference/api/keys/keys.create.md) | a new key; the token once |
| [`keys.update`](../reference/api/keys/keys.update.md) | name, description, IPs, surfaces, narrower grants |
| [`keys.rotate`](../reference/api/keys/keys.rotate.md) | a new token, old one in grace |
| [`keys.revoke`](../reference/api/keys/keys.revoke.md) | stop a key for good |
| [`keys.check`](../reference/api/keys/keys.check.md) | would this key be allowed this Op here |
| [`keys.usage`](../reference/api/keys/keys.usage.md) | calls by Op, surface and IP |
| [`keys.audit`](../reference/api/keys/keys.audit.md) | the key's audit entries |

Any member can create its own personal tokens without `keys:write`. A member without `keys:read` lists, reads,
updates, rotates and revokes only those, and reads only their usage.
