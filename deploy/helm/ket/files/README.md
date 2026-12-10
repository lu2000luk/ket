Files the chart ships into the cluster when `monitoring.*` is on: `ket-rules.yaml` (the `spec` of the
PrometheusRule: `groups:` of alert rules) and `dashboards/*.json` (Grafana dashboards, one ConfigMap each, labelled
for the Grafana sidecar). They are copies of `deploy/prometheus/ket-rules.yaml` and `deploy/grafana/*.json`
(roadmap #125); until those exist the chart renders no PrometheusRule and no dashboard ConfigMaps.
