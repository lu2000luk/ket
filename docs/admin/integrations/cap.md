# Cap

[Cap](https://trycap.dev) is a self-hosted proof-of-work CAPTCHA. The `cap` integration

- imports each site key's challenge statistics (challenges, solved, failed, rate-limited, time to solve, countries),
  for dashboards and alert rules;
- checks visitors' tokens in scripts, for example before an AI request or a form handler does any work;
- turns Cap's security and attack notices into incidents.

Cap's statistics name no user, so nothing here reaches user profiles or cohorts.

## Connect the statistics

**With a share link** (no admin access in Ket):

1. In the Cap dashboard, open the site key and create a share link: `https://cap.example.com/share/<32 characters>`.
2. In Ket, add a `cap` integration to the environment the numbers belong to and paste the link in "Share links".
   For several site keys, paste their links separated by commas.

**With an API key**: in Cap, create a read-only key under Settings, "API and MCP", limited to the site keys Ket may
see. In Ket, set "Cap server URL" and "API key"; "Site keys" narrows the import further.

"Test connection" reads one page. The first import then fetches today and yesterday by the hour and, by "History at the
first import", the last 91 days (or all time) by the day.

| Setting | Default | |
|---|---|---|
| `share_link` | | credential; one or more links |
| `url`, `api_key` | | the server and a read-only key (credential) |
| `site_keys` | all | the keys to import with the API key, and to accept in token checks |
| `secret` | | credential for token checks: one secret, or `<site key>=<secret>, <site key>=<secret>` |
| `env_id` | the install's | where the numbers land, for organization and project installs |
| `poll_interval_s` | `300` | 60 to 86400 |
| `backfill` | `last91days` | or `alltime`, `none` |
| `verify_timeout_ms` | `3000` | 100 to 10000 |
| `forward` | `false` | send incidents through the default alert routes |

How the numbers are kept:

- Days and hours are UTC, as Cap counts them. Reading an hour again replaces its value, so imports never count twice.
- Yesterday is read once more after 00:10 UTC. After an outage longer than a day, the missing days come from Cap's
  daily statistics.
- `integrations.backfill` with a `from` adds older days. Days already held by the hour stay as they are.
- The time to solve and the countries are one value per day. With an API key Cap only reports countries for all
  time, so Ket stores how much each country grew during the day: they start with the first import and have no history.
- A share link does not tell its site key. Ket names it `share:<12 characters>` and shows the name you gave the key
  in Cap.
- Three missed imports mark the integration `degraded`. So does a share link or site key that cannot be read while
  others can: those are still imported.

## Dashboards, queries and alerts

The web analytics page shows "Cap challenges" (challenges, solved, failed, time to solve, against the previous
period) in environments with a `cap` integration. The widgets `cap.overview` and `cap.countries` can be added to any
dashboard.

`imported_metrics.query` returns the same numbers:

```bash
curl -s "$KET_URL/api/v1/environments/$ENV_ID/imported-metrics/query" \
  -H "Authorization: Bearer $KET_API_KEY" -H "Content-Type: application/json" \
  -d '{"metrics": ["cap.challenges", "cap.failed_ratio"], "date_range": {"from": "-7d"}, "interval": "day", "group_by": ["site_key"]}'
```

Metrics: `cap.challenges`, `cap.verified`, `cap.failed`, `cap.rate_limited`, `cap.solve_rate`, `cap.failed_ratio`,
`cap.avg_latency` (ms), `cap.country`.

In an [alert rule](../alerts.md), pick `import.cap.failed_ratio` (for example over 0.3 for an hour), or `import.value`
with the filter `metric` for any of the others.

## Check tokens in scripts

Set "Site key secret" to the secret Cap showed when you created the site key. Your page sends the widget's token with
the request; the script checks it:

```ts
http.route("POST /signup").handle = async (ctx) => {
  const { token } = await ctx.request.json();
  const check = await utils.cap.verify("cap", token);
  if (!check.success && !check.unavailable) return new Response(check.error, { status: 403 });
  return { ok: true }; // create the account here
};
```

- A token is single use. Checking the same one twice fails with `Token not found`.
- `unavailable: true` means the Cap server did not answer within `verify_timeout_ms`: the token was not judged. The
  example lets the visitor in; refuse instead where that is the safer mistake.
- `action`, `riskFlags` and `behavior` are filled when Cap sends them.
- A token of another site key fails without asking Cap. A site key without a secret in the integration is an error,
  because it is a setup mistake.

It needs no capability and works in every hook. The Op `cap.verify` does the same for your own servers.

## Webhooks

Optional. In Cap, add a webhook with the integration's inbound URL (its detail page, "Inbound") and set the signing
secret Cap shows you there as the endpoint's secret: `integrations.rotate_inbound_secret` with `secret`.

| Cap sends | Ket does |
|---|---|
| `cap.event`, `cap.digest` | reads the statistics at once, at most once a minute |
| `cap.security` | opens an incident per advisory, `high` and `critical` as critical; resolve it once Cap is updated |
| `cap.account_attack`, `cap.account_sms_fraud`, `cap.account_send_held` | opens a warning that ends 30 minutes after the last notice |
| anything, test sends too | runs the environment's `webhooks.receive:<name>` handlers with `{source, status, incidents, raw}` |

A `cap.event` holds one challenge, but it is not counted by itself: Cap sends only the events your webhook's
conditions match and drops some under load, so the sum would not agree with Cap's own statistics.

## When it fails

| Message | Cause |
|---|---|
| `Cap does not know it (HTTP 404)` | the share link was revoked or expired: create a new one |
| `Cap refused the API key` | the key was deleted: create a read-only one |
| `the API key does not see site key …` | the key is limited to other site keys, or the site key is gone |
| `Cap limits the requests (HTTP 429)` | more share links than Cap's 30 requests per 10 seconds allow: use an API key |
| `Invalid site key or secret` in token checks | the secret in the integration belongs to another site key |
