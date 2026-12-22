# Uptime Kuma

The `uptime_kuma` integration connects [Uptime Kuma](https://github.com/louislam/uptime-kuma) 2.x three ways; use any
of them:

- a monitor that goes down becomes a Ket incident and resolves when it is up again;
- a public status page's history shows on Ket dashboards;
- Ket reports its own health to a Kuma push monitor, so Kuma alerts you when Ket is down.

Kuma has no API for managing monitors, so Ket does not create or change them.

## Alerts into Ket

1. In Ket, add an `uptime_kuma` integration. Ket shows its inbound URL and a secret of the form `ket:<password>` once.
2. In Kuma, add a notification of type **Webhook**, "Post URL" the inbound URL, "Request Body" the JSON preset. Give it
   the secret in one of two ways:
   - in the URL: `https://ket:<password>@ket.example.com/i/v1/hooks/whk_…`;
   - or under "Additional Headers": `{"Authorization": "Basic <base64 of ket:<password>>"}`.
3. Turn the notification on for the monitors you want.

| Kuma sends | Ket does |
|---|---|
| down | opens an incident "<monitor> is down" of the severity you set (default `critical`), keyed by the monitor |
| up | resolves it |
| maintenance | resolves it without notifying |
| pending (a retry) | nothing |
| test, certificate expiry | no incident; only the script handlers |

Every notification also runs the environment's `webhooks.receive:<name>` handlers with
`{source: "uptime_kuma", status, incidents, raw}`. "Notify through the default alert routes" sends the incidents to
your Ket channels too.

Kuma does not send again what it could not deliver. When a status page is set (below), an incident whose monitor is up
on that page is resolved even if the "up" notification was lost.

## A status page on dashboards

Set "Uptime Kuma URL" and "Status page slug" (`main` for `https://status.example.com/status/main`). The page must be
published; no login is needed. Ket reads it every minute (`poll_interval_s`, 60 to 3600) into two metrics per monitor:

- `uptime.up`: the share of checks that were up. Pending and maintenance checks do not count.
- `uptime.ping`: the average response time in ms.

Kuma's page keeps the last 100 checks of a monitor, so history starts when you connect it, and a gap longer than 100
checks stays a gap.

Add the "Uptime" widget (`uptime.monitors`) to a dashboard, query `imported_metrics.query` with
`"group_by": ["monitor"]`, or alert with `import.value` and the filters `metric: uptime.up` and `monitor: <id>`.

## Ket's health to Kuma

1. In Kuma, add a monitor of type **Push** and copy its push URL.
2. In Ket, paste it in "Push URL". "Push every" must not be longer than the monitor's heartbeat interval; both are
   60 seconds by default.

Every push checks the readiness of all of Ket's nodes, as `/_health/ready` does. It reports `up`, or `down` with the
node and the failing checks in the message (`ket@10.0.0.4: clickhouse`; a node shutting down for a rolling deploy does
not count while another is ready), and as response time the round trip to the
app database and the analytics database. When Ket is down altogether the pushes stop, and Kuma alerts on their
absence.

A push Kuma refuses (`Monitor not found or not active.`) shows on the integration and marks it `failing` after three
checks, or `degraded` when it also reads a status page, whose import goes on. "Test connection" sends one `up`.

One such install is enough: an organization install covers the whole server.
