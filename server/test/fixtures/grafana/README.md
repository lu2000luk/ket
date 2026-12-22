Grafana fixtures (12 §7, roadmap #239), written from Grafana's documentation (no live Grafana):

- `alert-firing.json`, `alert-resolved.json`: Grafana Alerting webhook contact point bodies (payload version 1,
  https://grafana.com/docs/grafana/latest/alerting/configure-notifications/manage-contact-points/integrations/webhook-notifier/).
- `infinity-query.json`: the POST body Grafana's Infinity data source sends to `insights.frame` after Grafana
  interpolated `${__from}`, `${__to}` and `${__interval_ms}` (deploy/grafana-examples/ket-product.json).
- `import/*.json`: self-made Grafana dashboards for the import (26 §19.2, #560) in the JSON model's shape
  (https://grafana.com/docs/grafana/latest/dashboards/build-dashboards/view-dashboard-json-model/); `*.plan.json` is
  what each becomes and `export/*.json` what each Ket tile kind exports as (`KET_GOLDEN_UPDATE=1` rewrites both).
