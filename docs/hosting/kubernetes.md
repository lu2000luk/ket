<!-- ket: aliases=guides/self-hosting/kubernetes.md -->
# Kubernetes and rolling upgrades

Ket runs on Kubernetes with the Helm chart in `deploy/helm/ket` (its [README](../../deploy/helm/ket/README.md)
has the install commands and the objects it creates). ClickHouse, Postgres and object storage are external.

## Role groups

Each group is its own workload, scaled and sized on its own:

- `edge` (`edge,state`): a StatefulSet. Every pod has a PersistentVolumeClaim for its write-ahead log
  (`KET_WAL_DIR`). Size it for the ingest you want to survive a ClickHouse outage: the WAL sheds new ingest at 80 %
  of `KET_WAL_MAX_BYTES`.
- `api` (`api,query,ai`), `scripts` (`scripts,state`), `jobs`: Deployments.
- `all`: one StatefulSet running every role, for a small cluster (`roles.all.enabled=true`, the four groups off).

The pods find each other through the headless service (`KET_CLUSTER_STRATEGY=k8s_dns`, libcluster's
`Kubernetes.DNS`); they need the same `KET_ERLANG_COOKIE`, from your Secret. Other strategies, for installs outside
Kubernetes: `gossip` (UDP multicast, several compose nodes on one network) and `epmd` (a fixed list of node names in
`KET_CLUSTER_QUERY`).

## Docs site

`docs.enabled=true` adds the docs site: a Deployment and Service `<release>-docs` running `ghcr.io/<owner>/ket-docs`
(the image repository plus `-docs`, same tag) with a read-only root filesystem. The Ingress sends `/docs` straight to
it, and the Ket pods get `KET_DOCS_UPSTREAM` pointing at the Service. `docs.editUrl`, `docs.publicUrl`,
`docs.versionsUrl` and `docs.features` (for example `{ feedback: true }`) set its options; every value is in
[The docs site and `/docs`](docs.md#with-kubernetes).

## Upgrading

Before an upgrade, take a backup and check the pending migrations: [Upgrading Ket](upgrades.md).

```sh
helm upgrade ket deploy/helm/ket -n ket --reuse-values --set image.tag=<new version>
```

1. The `migrate` Job runs `ket schema up` before any pod changes. If it
   fails, the upgrade stops with the old pods still serving.
2. Pods are replaced one at a time. A Deployment starts the new pod first and waits for it to be ready. The edge
   StatefulSet stops one pod, then starts its replacement on the same volume.
3. A stopping pod drains (SIGTERM):
   - readiness answers 503 (`/_health/ready` check `draining`), so the Service stops sending it requests;
   - for `KET_DRAIN_DELAY_MS` (default 5000) it refuses new ingest with `503` and `retry-after: 1`; the SDKs retry
     and land on another pod;
   - then the node stops in order: listeners first (requests in flight finish), batchers flush to ClickHouse
     (up to 10 s), the WAL commits.
4. A new edge pod replays what its predecessor's WAL still held from the batchers' checkpoints. An event that was
   answered 200 is in the WAL and reaches ClickHouse exactly once; this is what the server test
   `test/ket/cluster/rolling_upgrade_test.exs` checks under load.

Keep `KET_DRAIN_DELAY_MS` well under `terminationGracePeriodSeconds` (chart defaults: 5 s and 60 s).

### Version skew

During an upgrade, old and new pods share the cluster. Releases at most one minor apart work together (same major;
1.4 with 1.5). A node that joins with a bigger gap is disconnected at once, with a log line naming both versions:
upgrade one minor at a time.

## Health

Liveness is `/_health/live` and readiness `/_health/ready` on the admin port 9090, which the chart keeps off the
Ingress and the NetworkPolicy keeps inside the release. See [Operating Ket](operations.md) for the checks.

## Monitoring the nodes

`krm.daemonset.enabled` runs the resource monitor on every node: [Install KRM](krm/install.md#kubernetes).

## Limits of the chart

- The `monitoring.*` switches ship the Prometheus alert rules and Grafana dashboards you put into the chart's `files/`
  folder. It is empty at first, so they render nothing. [Grafana](../admin/integrations/grafana.md) generates
  dashboards instead.
- workerd runs inside the scripts container (`KET_WORKERD_MODE=nocgroup`), bounded by the pod's limits; there is no
  sidecar mode.
- No kind/k3d end-to-end run is part of CI; `just helm-check` lints and renders the chart.
