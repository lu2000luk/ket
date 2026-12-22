# Alertmanager

Prometheus Alertmanager and Ket work together both ways:

- the `alertmanager_receiver` integration takes Alertmanager's notifications and turns each alert into a Ket incident;
- the [`alertmanager` channel](README.md#kinds) sends Ket's alerts to Alertmanager, into your existing routing.

## Alerts into Ket

1. In Ket, add an `alertmanager_receiver` integration to the project or environment. It shows the inbound URL and a
   secret once.
2. Add a receiver to `alertmanager.yml`:

```yaml
route:
  receiver: ket
receivers:
  - name: ket
    webhook_configs:
      - url: https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q
        send_resolved: true
        http_config:
          authorization:
            type: Bearer
            credentials_file: /etc/alertmanager/ket-secret
```

3. Reload Alertmanager and send a test alert:
   `amtool alert add HighLoad severity=page instance=db-1 --alertmanager.url=http://localhost:9093`.

Each element of `alerts[]` is one incident of source `alertmanager`, keyed by the integration and its `fingerprint`. Firing opens it, a
repeat counts up the open one, resolved closes it. The replicas of a highly available Alertmanager send the same
fingerprint to the same integration, so they share the incident. Give each separate Alertmanager (staging, production)
its own integration: alerts with the same labels then stay apart.

- Title: `alertname`; summary: the annotation `summary`, else `description`.
- Severity: the label `severity` (`critical`, `error`, `warning`, `info`; `page` and `high` count as critical, `none` as
  info, anything else as error).
- Labels are kept; annotations become `annotation.<name>`, links `url.generator` and `url.alertmanager`.

"Notify through the default alert routes" (`forward`) also sends new and resolved incidents to your Ket channels. Leave
it off when Alertmanager already notifies the same people. Do not combine it with an `alertmanager` channel that points
at the same Alertmanager and routes back to Ket: the alert would come around again.

An environment install runs the environment's `webhooks.receive:<name>` handlers with
`{source, status, incidents, raw}`.

Only payload version 4 (Alertmanager 0.16 and later) is accepted.

## With the Prometheus data source

A `prometheus` integration has the same endpoint, so one install can answer PromQL queries and take that server's
alerts. An install made before this existed gets its inbound URL the next time you save it; "Rotate secret" then shows
a secret.
