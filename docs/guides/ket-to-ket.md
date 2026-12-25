# Ket to Ket

One Ket instance can share data and Ops with another: a partner reads some of your events, a head office reads
its subsidiaries, a staging instance calls the flags of production. The instance that gives access is the
**sharing** side, the one that uses it the **connecting** side. An instance can be both, with any number of peers.

Connecting copies nothing. After it, the connecting side can [query](#query-shared-data) what is shared,
[copy](#copy-data-here) it, [call Ops](#call-ops), [use both in scripts](#use-it-from-a-script) and [send its own data](#send-data-as-it-comes-in). The sharing side decides what the other one may read and call, and can end it
at any time.

```sh
# on the sharing instance: read-only events and flags of one project
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/ket_shares \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"name": "partner", "projects": ["prj_…"], "data_kinds": ["events", "flags"]}'
```

The answer holds the share key (`ket_shr_…`) once.

In the dashboard: organization settings → **Ket shares** → **New share**. The form lists the Ops the draft allows while
you edit, and tests a row filter on the newest rows of an environment (`ket_shares.preview` does both in the API).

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

In the dashboard: the environment's settings → **Integrations** → **Add integration** → **Ket** → **I have a share key**.

### With a pairing code

In the dashboard:

1. On the sharing instance, an instance admin opens organization settings → **Ket shares** → **Requests** and sets
   **Take requests** to 30 minutes.
2. On the connecting instance, open the environment's settings → **Integrations** → **Add integration** → **Ket** →
   **Ask for access**. Send the request and read the code to the other admin. The integration page shows the code until
   the request is decided.
3. On the sharing instance, open the request, turn off what you do not want to give, type the last 4 characters of the
   code you were told and approve. The page never shows those characters itself, so a request that somebody else sent
   cannot be approved by habit.

With the API:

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

3. On the sharing instance, find the request by its code and approve it, or less than it. `code` (whole, or its last 4
   characters) makes Ket refuse the approval of any other request:

   ```sh
   curl "https://ket.example.com/api/v1/orgs/<org_id>/peering/requests?code=KET-7F3K-9QXT-2M8D" \
     -H "Authorization: Bearer ket_pat_…"
   curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/peering/requests/<kpr_id>/approve \
     -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
     -d '{"code": "KET-7F3K-9QXT-2M8D", "data_kinds": ["events"]}'
   ```

4. Within seconds the integration `partner` appears on the connecting instance. `ket_peers.pair_status` shows how a
   pairing stands, `ket_peers.pairings` lists all of the environment.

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

The analytics database applies the filter: the share has a database user of its own (on DuckDB, views of its own) that
sees only the matching rows. So it also holds for raw SQL. This works through the [abilities below](#query-shared-data).
Other Ops would show the rows the filter hides, so on a filtered kind they answer `forbidden` with `details.reason`
`row_filter`, and so does everything computed over the kind: cohorts and computed values, experiment results, message
statistics, alert previews.

A filter compares, calculates and searches text (`==`, `in`, `<`, `+`, `contains`, `startsWith`, `matches`, `has`, ...).
`inCohort`, `inCidr`, `semver`, `exists` and `all` have no form in the database; saving a share with one is refused.
On merged tables (`users`, `sessions`, `crashes`, `feedback`, `ai_requests`) a filter is only applied when users are
copied; queries then do not see that table.

Those Ops of other features need the data kinds they read, and a pattern in `ops` that names them. For example
`experiments.results` needs `events` and `users` in `data_kinds` and `experiments.*` in `ops`. Ops that can read
anything (`product_metrics.preview`, `script_logs.query`, `alert_rules.test`) need every data kind.

## Query shared data

All of these run live on the sharing instance and are read-only. `integration` is the name of the `ket` integration.

- **Insights:** `ket_peers.query` takes an insight as `insights.query` does and answers the same. Or name the other
  environment as the `source` of an insight here, `peer:<int_id>/<env_id>`: `insights.query`, saved insights and
  dashboard tiles then ask the other instance each time. `insights.sources` lists these sources, the insight editor has
  them in its source picker. A script asks with `utils.ket.connect(name)` instead, which checks its `ketPeers` grant.
- **SQL:** `ket_peers.sql` runs a SELECT, in KetQL or the SQL of the other side's analytics database. The share needs
  `sql: true` and `pii: "raw"`, because the values of a query cannot be masked. Only the views of the shared data kinds exist.
- **Traces, logs and metrics:** the other instance is a source of the [federated queries](opentelemetry.md) here, named
  like the integration, or `<integration>/<project>/<env>` when the share reaches several environments. `obs.sources`
  lists it. A source that does not answer leaves the rest of the result in place.

```sh
curl -X POST https://local.example.com/api/v1/environments/<env_id>/ket_peers/partner/sql \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"env": "shop/production", "query": "SELECT event, count() AS n FROM events GROUP BY event"}'
```

`env` names an environment of the other instance (id, slug, or project and environment). Leave it out when the share
reaches only one.

## Copy data here

`sync` in the integration's settings copies environments of the other instance into yours:

```sh
curl -X PATCH https://local.example.com/api/v1/orgs/<org_id>/integrations/<int_id> \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"config": {"sync": [{"remote_env": "shop/production", "env_id": "env_…", "kinds": ["events", "users"]}]}}'
```

| Setting | Meaning | Default |
|---|---|---|
| `sync[].remote_env` | the environment to copy: id, slug or `project/environment` | |
| `sync[].env_id` | the environment here that receives it | the integration's own |
| `sync[].kinds` | `events`, `users`, `traces`, `logs`, `metrics` | all of them |
| `sync[].continuous` | `false` copies only when you start a backfill | `true` |
| `interval_s` | seconds between two runs, 60 to 3600 | 60 |
| `dsr_forward` | [report erasures](#erasures) to the other side | `false` |

- **Each row once.** A run starts 10 minutes before the last one ended, so rows that arrived late are found, and rows
  that are already here are left out. Once a day the hourly counts of the last 7 days are compared, and an hour that
  differs is copied again; hours the same run copied wait for the next comparison. The first run copies those 7 days.
- **Older data.** `integrations.backfill` copies a time range, newest day first. A backfill that stopped continues where
  it was when you start it again with the same range.
- **How it looks here.** Events have the source `import:ket`, telemetry `peer:<integration>`. Events keep their id. People
  are matched by app user id and anonymous id. The property rules of your environment apply. Rows the other instance
  copied from somebody else are not passed on.
- **What a masked share gives.** Tagged properties read `[pii]`, telemetry has no user, and users come without tagged
  properties. A tagged `$current_url` also hides the host, path, UTM values and click ids that came from it, a tagged
  `$referrer` its domain.
- **Not copied:** region, city and the bot mark of events, and users without an app user id.

### Erasures

When the sharing instance erases a person ([data subject requests](../admin/compliance/dsr-api.md)), the next run removes that person from your copy. A person
you know only from the copy is erased here completely, as a request with the reference `peer:<int_id>`. The other side
sends salted hashes, so you learn nothing about people you do not have. It keeps them for a year
([`KET_PEERING_DSR_LOG_DAYS`](../reference/env-vars.md#ket_peering_dsr_log_days)): after a longer pause, delete the copy and start again.

With `dsr_forward` your own erasures are reported the same way. Nothing is erased there by itself: its admins get a
request of type `manual` for each person they know. The share must give `events`.
The hashes of everybody erased in the copied environment are sent, also of people the other side does not know.

## Call Ops

`ket_peers.ops` lists the Ops the share allows, with `schemas: true` also their input. `ket_peers.op` runs one:

```sh
curl -X POST https://local.example.com/api/v1/environments/<env_id>/ket_peers/partner/op \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"op": "flags.list", "input": {"env_id": "env_…"}}'
```

The ids in `input` are those of the other instance. The caller needs the Op's own permission here too, and
`integrations:write` when the Op changes something. The audit log of the sharing instance has the Op with the share as
actor; the one here has who called it, without the input. With `wait: true` a long run is waited for, at most
`timeout_ms`; else its handle comes back.

An assistant can run it too: an Op that writes waits for your approval first, and a read-only MCP connection does not
offer `ket_peers_op` at all.

## Use it from a script

`utils.ket.connect(name)` gives a [script](../scripts/writing.md) the other instance, by the name of its integration.
The script declares the peer; `"write"` is for Ops that change something there.

```ts
capabilities({ ketPeers: { partner: "write" } });

events.event("signup").trigger.background = async (ctx) => {
  const appId = ctx.user?.appId;
  if (!appId) return; // an anonymous user has no id on the other instance

  const partner = utils.ket.connect("partner");
  const user = await partner.users.get({ appId });
  if (user?.props.plan === "pro") await partner.computed.set("referred", true, { user: { appId } });

  const { flags } = await partner.op("flags.list", { limit: 20 });
  const top = await partner.sql("SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC LIMIT 5");
  console.log("partner", { flags: flags?.length, top: top.rows });
};
```

| Method | Runs there |
|---|---|
| `op(name, input, { timeoutMs, env, wait })` | any Op the share allows |
| `sql(query, params, { dialect })` | one SELECT; `params` are the values of `{name:Type}` in it, `dialect: "raw"` is the SQL of its analytics database |
| `info()` | nothing: version, data kinds and environments, as of the last handshake |
| `events.trigger`, `users.get`, `insights.run`, `flags.get`, `flags.override`, `computed.get`, `computed.set`, `computed.delete` | the same as the local function of that name |

- **Environment.** `env_id`, `project_id` and `org_id` of an input are filled in: the only environment the share reaches, else the
  one with the slug of the script's own. Name another with `env`, or once in `connect("partner", { env: "shop/staging" })`.
- **Users** are named by `appId`. A `usr_` id differs on every instance, so an `id` must come from the other one.
  `users.get` answers `null` only when the other instance does not have that user; a name that is not connected here throws
  `not_found`.
- **Refusals.** What the share does not allow throws `forbidden_capability` with `details.peer_scope`, the share as this
  side knows it.
- **Time.** A call waits at most for the least of the hook's deadline, `timeoutMs` and `KET_PEERING_CALL_TIMEOUT_MS`, then throws
  `deadline_exceeded`. A call crosses the network, so prefer `.background` hooks. It counts as a [connector query](../scripts/limits.md) of the run.
- **Types.** `ket types` writes the Ops of each peer with their input and output, so `op("…")` completes and checks. Run it
  again after the share changed and the next handshake.
- **Tests.** `ket_peers.op:partner:flags.list` in `mocks.ops` answers one Op. A write never runs in a test.

## Send data as it comes in

An instance near its users (the edge) can send what it collects to a central one, all the time.

1. On the central instance, say what the share takes and where it goes. `filter` is optional:

   ```json
   {
     "push": {
       "events": {"env_id": "env_…", "filter": "event.name != \"debug\""},
       "logs": {"env_id": "env_…"},
       "alerts": {"env_id": "env_…", "filter": "alert.severity == \"critical\""}
     }
   }
   ```

   The kinds are `events`, `traces`, `logs`, `metrics` and `alerts`. Run `ket_peers.handshake` on the edge, or wait for
   the hourly one.
2. On the edge, add a [forward rule](opentelemetry.md#forwarding-to-other-backends) with the integration as `destination`.
   It filters, samples and scrubs before anything leaves.

While the connection is down, the data waits in the edge's write-ahead log for up to 15 minutes or 512 MiB
(`KET_FORWARD_MAX_LAG_S`, `KET_FORWARD_MAX_LAG_BYTES`); raise both when your uplink fails for longer. Events that are sent twice
are stored once.

Events arrive with `$peer`, the name of the sending instance. An event that was in an environment before is not stored
there again, so two instances may send to each other. An incident opens an alert incident of the source `ket_peer` on
the central instance, which notifies through that environment's default routes and closes it when the edge does.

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

## In the dashboard

The page of a `ket` integration has these tabs:

| Tab | What it has |
|---|---|
| Overview | version, protocol, shared data, expiry, last contact and **Refresh** (`ket_peers.handshake`) |
| Ops | every allowed Op with its input form and **Run** |
| Copies | the environments copied here (`sync`), a backfill and the runs |
| Push | the forward rules that send to this instance, and what it takes |
| Queries | insights and SQL on the shared environments |

A share's page has its key, what it allows, and its calls and errors over time.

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
| `forbidden` with `reason` | the share does not allow the call: `mode`, `data_kinds`, `ops`, `allow_destructive`, `sql`, `row_filter`, `push`, `pii` or `scope` (project or environment) | the sharing admin changes that field with `ket_shares.update` |
| "names no environment", "shares no environment" | `env` or `remote_env` is missing or not shared | use a name from the message |
| the integration shows `erasures not forwarded` | the other instance does not take them: an older version, or a share without `events` | upgrade it or change the share, or set `dsr_forward` to `false` |
| events or alerts are not sent | the share has no `push` for the kind, or the handshake is older than the change | change `push`, then `ket_peers.handshake` |
| a script gets `forbidden_capability` with `details.peer_scope` | the share does not allow the Op | the sharing admin adds it with `ket_shares.update`, then `ket_peers.handshake` here |
| `code_mismatch` | something between the two instances changed the request | check the address and proxies; do not approve |
| `too_large` | the other instance answered more than this one reads | raise the `KET_PEERING_MAX_…` variable the message names |
| `rate_limited` | the share's own limit | raise `limits`, or call less |
