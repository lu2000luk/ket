# Ket Helm chart

Ket on Kubernetes (docs/plan/08 §5.2, roadmap #126). ClickHouse, the app database (Postgres) and object storage are
external: point the chart at them. The guide with the upgrade procedure is
[docs/hosting/kubernetes.md](../../../docs/hosting/kubernetes.md).

## Install

```sh
kubectl create namespace ket
kubectl -n ket create secret generic ket-secrets \
  --from-literal=KET_SECRET_KEY_BASE="$(openssl rand -base64 48)" \
  --from-literal=KET_ENCRYPTION_KEYS="k1:$(openssl rand -base64 32)" \
  --from-literal=KET_ERLANG_COOKIE="$(openssl rand -hex 32)" \
  --from-literal=KET_APP_DB_URL=postgres://ket:...@pg:5432/ket \
  --from-literal=KET_CH_USER=ket --from-literal=KET_CH_PASSWORD=...
helm install ket deploy/helm/ket -n ket \
  --set image.repository=ghcr.io/<owner>/ket \
  --set publicUrl=https://ket.example.com --set ingress.host=ket.example.com \
  --set clickhouse.url=http://clickhouse:8123/ket
```

## What it creates

| Object | Role group | Notes |
|---|---|---|
| StatefulSet `<release>-edge` | `edge,state` | one PVC per pod for `KET_WAL_DIR`; ingest, flags, OTLP, the `state` group |
| Deployment `<release>-api` | `api,query,ai` | dashboard, REST, MCP, query, AI gateway |
| Deployment `<release>-scripts` | `scripts,state` | workerd runs inside the container (`KET_WORKERD_MODE=nocgroup`): the pod limits bound it |
| Deployment `<release>-jobs` | `jobs` | Oban queues, exports, backups |
| StatefulSet `<release>-all` | `all` | `roles.all.enabled=true` instead of the four above, for small clusters |
| Services | | one ClusterIP per group, `<release>-headless` for Erlang clustering (`KET_CLUSTER_STRATEGY=k8s_dns`) |
| Ingress | | edge paths (`/i`, `/f`, `/c`, `/ofrep`, `/otlp`, `/logpush`, ...) to the edge pods, the rest to api |
| Job `<release>-migrate` | | `ket schema up` as a pre-install/pre-upgrade hook; pods start with `KET_AUTO_MIGRATE=false` |
| PodDisruptionBudget, HPA | | per group (`roles.<group>.pdb`, `.hpa`); no HPA for `edge`, whose removed pods would keep unflushed WAL |
| NetworkPolicy | | HTTP from anywhere, Erlang distribution (EPMD 4369 and `cluster.distPort`) and the admin port within the release |
| Deployment and Service `<release>-docs` | | `docs.enabled=true`: the docs site image (`<image.repository>-docs`); the Ingress sends `/docs` to it and Ket gets `KET_DOCS_UPSTREAM` |
| DaemonSet `<release>-krm` | | `krm.daemonset.enabled=true`: the node agent on every node (`<image.repository>-krm`), enrolled with the key in `krm.daemonset.enrollmentKeySecret` |
| ServiceMonitor, PrometheusRule, dashboards | | `monitoring.*`; the rules and dashboards come from `files/` (filled by roadmap #125) |

## Values

`values.yaml` documents every value. The ones most installs set: `image.repository`, `publicUrl`, `ingress.*`,
`clickhouse.url`, `appDb.url` (or `KET_APP_DB_URL` in the secret), `storage.url`, `secrets.existingSecret`,
`roles.<group>.replicas` and `.resources`, `roles.edge.wal.size`.

Secrets never go in values: the chart only references the Secret you created (`secrets.existingSecret`).

## Rolling upgrades

`helm upgrade` runs the migrate Job first, then replaces pods one at a time (`maxSurge: 1`, `maxUnavailable: 0`;
the edge StatefulSet in reverse ordinal order). A stopping pod drains: readiness fails and new ingest answers
`503` with `retry-after: 1` for `upgrade.drainDelayMs`, then it stops, flushing its batchers; whatever is left in
its WAL is replayed by the pod that takes over its volume. Releases one minor apart run side by side; a node more
than one minor apart is disconnected from the cluster.

## Checking the chart

`just helm-check` (or `cd deploy/helm && mise x -- node check.mjs`) runs `helm lint --strict` and `helm template`
with the default, `all`, monitoring and docs value sets and asserts the rendered objects. CI runs it in the `helm` job.
