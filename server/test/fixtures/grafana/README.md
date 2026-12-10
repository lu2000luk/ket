Grafana fixtures (12 §7, roadmap #239), written from Grafana's documentation (no live Grafana):

- `alert-firing.json`, `alert-resolved.json`: Grafana Alerting webhook contact point bodies (payload version 1,
  https://grafana.com/docs/grafana/latest/alerting/configure-notifications/manage-contact-points/integrations/webhook-notifier/).
- `infinity-query.json`: the POST body Grafana's Infinity data source sends to `insights.frame` after Grafana
  interpolated `${__from}`, `${__to}` and `${__interval_ms}` (deploy/grafana/dashboards/ket-product.json).
