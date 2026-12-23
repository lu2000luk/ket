# Annotations

An annotation marks a moment or a time range on every time chart: "Deployed 4.2.0", "Black Friday campaign",
"Checkout errors above 2 %". When a number jumps, the reason is on the chart.

```sh
npx @ket/cli annotate "Launched the new checkout" --env production --tag launch --project prj_…
```

Ket writes most of them by itself: deploys, releases, flag changes, experiments, incidents and broadcasts. You add
the rest from a chart, an SDK, CI or a script.

## On a chart

A moment is a thin line, a range a tinted band. The icons under the time axis tell the kind; icons that would overlap
become a number. Point at one for its text, time and links; click it to keep the card open.

| To add | Do |
|---|---|
| a moment | right-click the chart → **Add annotation here**, click the strip under the axis, or press `A` on a focused chart |
| a range | hold Shift and drag over the chart, or drag along the strip |

Times snap to the chart's intervals (whole days on a daily chart); hold Alt while you click or drag for the exact
time. Enter saves. The text takes inline Markdown: bold, italics, code and links.

An annotation made on an insight belongs to that insight, one made on a dashboard to that dashboard. Change **Every
chart**, **This dashboard** or **This insight** in the form.

| Where it belongs | Where it shows |
|---|---|
| project | every time chart of the project |
| dashboard | the tiles of that dashboard |
| insight | that insight, wherever it shows |

An annotation can also be limited to one environment.

The annotations button in the toolbar of a dashboard or an insight hides them, or picks the kinds to show. The choice
is in the page's address (`?annotations=deploy,incident` or `?annotations=off`), so a shared link shows the same.

A chart shows the newest 1,000 annotations of its range. When there are more, an icon left of the strip says so: pick
fewer kinds or a shorter range to see the older ones.

## Automatic annotations

| Kind | Marks | Default |
|---|---|---|
| `deploy` | a release deployed to an environment, reported by an SDK, CI or a forge | production environments |
| `release` | a new release seen for the first time | on |
| `flag` | a flag switched, its rules, rollout or variants changed, a halted rollout, a failed scheduled change | production environments |
| `experiment` | started, stopped, concluded | on |
| `incident` | the range from firing to resolved | on |
| `broadcast` | the range of a run | on |
| `script_deploy` | a script deploy or rollback, canary steps, a quarantined script | production environments |
| `ai_routing` | a routing rule or an alias target changed | off |
| `infra` | a WAF rule, DNS record, cache purge or page rule changed in [Cloudflare](cloudflare.md) | on |

Switch kinds and choose their environments under **Settings → Annotations**, or with
[`annotations.settings_update`](../reference/api/insights/annotations.settings_update.md). Ket records every kind
whatever the switches say, so a kind you switch on shows its history. Automatic annotations are kept for 730 days
(30 to 3650); notes are kept until you delete them.

An automatic annotation cannot be edited or deleted, only hidden: right-click it → **Hide from charts**.

## The list

**Annotations** in the sidebar lists them all, with filters by kind and place and a text search. A row opens the
chart around its time. Select rows to hide, show or delete many at once; **Show hidden** brings back the hidden ones.

## From CI

Create a service account key with `insights:write` for the project (**Settings → API keys**) and store it as a secret of the
CI. `--project` takes the project id, or set `project` in `ket.config.ts`.

| Flag | |
|---|---|
| `--at`, `--end` | ISO 8601, epoch seconds or milliseconds, or `now`; default now, no end |
| `--env` | an environment's slug or id; `all`, or nothing: every environment |
| `--tag` | repeat for more than one |
| `--link` | where the card's link goes |

If your CI already reports deploys as releases (`ket sourcemaps upload`, [forges](forges.md)), the deploy is on the
charts without this.

### GitHub Actions

```yaml
- run: >-
    npx @ket/cli annotate "Deployed $GITHUB_REF_NAME" --env production --tag deploy --project prj_…
    --link "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/commit/$GITHUB_SHA"
  env:
    KET_URL: https://ket.example.com
    KET_TOKEN: ${{ secrets.KET_TOKEN }}
```

### GitLab CI

```yaml
annotate:
  stage: .post
  image: node:24
  rules:
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
  script:
    - npx @ket/cli annotate "Deployed $CI_COMMIT_SHORT_SHA" --env production --tag deploy --project prj_… --link "$CI_PIPELINE_URL"
```

Set `KET_URL` and a masked `KET_TOKEN` under **Settings → CI/CD → Variables**.

### Kubernetes rollouts

Mark the rollout as a range, once it is done:

```sh
start=$(date +%s)
kubectl set image deployment/web web=registry.example.com/web:4.2.0
kubectl rollout status deployment/web --timeout=10m
npx @ket/cli annotate "Rolled out web 4.2.0" --at "$start" --end now --env production --tag deploy --project prj_…
```

### Without Node

```sh
curl -X POST https://ket.example.com/api/v1/projects/prj_…/annotations \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" \
  -d '{"text": "Deployed 4.2.0", "env_id": "production", "tags": ["deploy"]}'
```

## From a server SDK

The key belongs to an environment, and the annotation goes there unless you name another one.

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });
await ket.annotations.create({ text: "Import finished", tags: ["import"] });
```

```go
client.Annotations.Create(ctx, ket.AnnotationInput{Text: "Import finished", Tags: []string{"import"}})
```

```elixir
KetSdk.Annotations.create(%{text: "Import finished", tags: ["import"]})
```

```kotlin
ket.annotations.create("Import finished", tags = listOf("import"))
```

`list` reads them back. The key needs `insights:write` to create and `insights:read` to list.

## From a script

```ts
capabilities({ annotations: "write" });

const started = Date.now();
// … the work …
await utils.annotations.create({ text: "Prices updated", at: started, endAt: Date.now(), tags: ["prices"] });
```

`"read"` allows `list`; `"write"` also `create`, `update` and `delete`.

## In exports, the agent and MCP

`insights.run`, `insights.query` and `dashboards.get` take `include: ["annotations"]` and return the ones in the
result's range, so "explain this chart" knows about the deploy. Webhook endpoints get `annotation.created`,
`annotation.updated` and `annotation.deleted` for the ones people, keys and scripts write.

## With Grafana

The [Grafana integration](../admin/integrations/grafana.md#annotations-both-ways) keeps both sides in step: Ket's
annotations in Grafana, Grafana's on Ket's charts, or both with edits and deletions. To show Ket's annotations in
Grafana without copying them, use the annotation query of the
[Ket data source](../admin/integrations/grafana.md#queries).

## Ops

[`annotations.list`](../reference/api/insights/annotations.list.md),
[`get`](../reference/api/insights/annotations.get.md),
[`create`](../reference/api/insights/annotations.create.md),
[`update`](../reference/api/insights/annotations.update.md),
[`delete`](../reference/api/insights/annotations.delete.md),
[`hide`](../reference/api/insights/annotations.hide.md),
[`unhide`](../reference/api/insights/annotations.unhide.md),
[`settings_get`](../reference/api/insights/annotations.settings_get.md) and
[`settings_update`](../reference/api/insights/annotations.settings_update.md). Reading needs `insights:read`, writing
`insights:write`, settings `insights:admin`.
