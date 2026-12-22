# Crash reporting

Ket collects errors and crashes from browsers, mobile apps and servers, groups them into **issues**, symbolicates
their stack traces and tells you when something new breaks. The browser SDK reports uncaught errors without extra
code; report a caught one yourself:

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com", appVersion: "web@1.4.2" });

try {
  JSON.parse("{");
} catch (e) {
  ket.captureException(e, { step: "import" });
}
ket.addBreadcrumb({ type: "ui", message: "clicked Import" });
```

## Sending crashes

| Sender | How |
|---|---|
| Ket's browser, mobile and server SDKs | built in: uncaught errors, `captureException`, `captureMessage`, breadcrumbs |
| Sentry SDKs | point the DSN at Ket: `https://<ket_pk_…>@ket.example.com/i/v1/sentry/1` (the key picks the environment) |
| Your own client | `POST /i/v1/envelope` with a Sentry-format envelope |
| An existing Sentry or GlitchTip | [crash import](../admin/integrations/crash-imports.md) pulls their issues in |

Envelopes can be up to 25 MiB compressed, so minidumps and attachments fit. Per environment,
[`crash_settings.update`](../reference/api/crashes/crash_settings.update.md) caps attachments (default 20 MiB) and
minidumps (default 100 MiB); an item over the cap is dropped and the crash is still kept.

Every crash also writes a `$crash` event, so crashes show up in insights next to everything else.

## Issues

Crashes with the same fingerprint form one issue. An issue has a status, a priority, an assignee and an activity
log.

| Status | Means |
|---|---|
| `unresolved` | open |
| `resolved` | fixed: `now` (reopens on a new crash after 60 s), `in_release` (reopens on a crash from a newer release) or `in_next_release` |
| `ignored` | hidden and silent: `forever`, until N more crashes, until N more users, or until a date; crashes are still recorded |

An issue that comes back after being resolved is a **regression**. Change issues one by one
([`issues.update`](../reference/api/crashes/issues.update.md)) or in bulk
([`issues.bulk_update`](../reference/api/crashes/issues.bulk_update.md)); merge duplicates with
[`issues.merge`](../reference/api/crashes/issues.merge.md).

### Grouping and ownership

Ket fingerprints a crash from its exception type and in-app stack frames. When that groups wrong, add rules
([`grouping_rules.update`](../reference/api/crashes/grouping_rules.update.md)):

```json
{"fingerprint_rules": [{"match": {"type": "TimeoutError", "path_glob": "src/net/**"}, "fingerprint": ["network-timeout"]}],
 "stack_rules": [{"match": {"path_glob": "**/node_modules/**"}, "action": "-app"}],
 "dry_run": true}
```

`dry_run: true` previews how many recent issues would group differently. Rules apply to new crashes only; history
is not regrouped. [Ownership rules](../reference/api/crashes/ownership_rules.update.md) assign issues by path or tag.

## Releases and symbolication

Send your release with every crash (`appVersion` in the browser SDK, the release in Sentry SDKs). Releases like
`web@1.4.2` sort by semver, which is how Ket knows which release is newer for regressions. Record deploys from CI
with [`releases.deploy`](../reference/api/crashes/releases.deploy.md) or a chart annotation:

```sh
ket annotate "Deployed web@1.4.2" --tag deploy
```

Minified JavaScript and native code need debug files to show readable stack traces. Upload them from CI with the
`ket` CLI:

```sh
ket sourcemaps upload ./dist --release web@1.4.2 --inject --wait
ket debug-files upload ./build/App.dSYM --type dsym --release ios@3.1.0 --wait
ket debug-files upload ./app/build/outputs/mapping/release/mapping.txt --type proguard --wait
```

`--inject` writes a debug id into each built file and its map, so lookups work without matching URLs. `--wait` gives up
after 10 minutes, or after `--wait-timeout <seconds>`. Supported: source maps, ProGuard/R8 mappings, dSYM, Mach-O, ELF, PE/PDB, Breakpad and WebAssembly. Debug files can also come
from [git forges](forges.md) and artifact sources.

**Release health** ([`release_health.get`](../reference/api/crashes/release_health.get.md)) shows crash-free
sessions and users per release and its adoption.

## Alerts

A crash alert rule ([`crash_alert_rules.create`](../reference/api/crashes/crash_alert_rules.create.md)) fires on any
(or all) of: a new issue, a regression, a frequency (N crashes in a window), N affected users, a priority, an
escalating issue. It sends to Slack, Discord, Teams, email, PagerDuty, a signed webhook or any integration, at most
once per issue per `action_interval_s` (default 30 minutes). `digest` turns email into an hourly, daily or weekly
summary. [`crash_alert_rules.test`](../reference/api/crashes/crash_alert_rules.test.md) sends a test.

## Scripts

```ts
crash.report = async (ctx) => {
  if (ctx.issue.isRegression) ctx.setPriority(5);
  if (ctx.crash.release?.startsWith("ios@")) ctx.addTags({ team: "mobile" });
};

crash.beforeGroup = async (ctx) => {
  if (ctx.crash.exceptions[0]?.type === "ChunkLoadError") ctx.setFingerprint(["chunk-load"]);
};
```

| Hook | Runs |
|---|---|
| `crash.report` | for each crash that passes the environment's filter (minimum level, new or regressed only, clients; at most 60 calls per issue per minute by default) |
| `crash.issueCreated`, `crash.regressed` | when an issue opens or comes back |
| `crash.beforeGroup` | before grouping: `setFingerprint` overrides the fingerprint |

A hook can `setPriority`, `addTags`, `assign`, `ignore`, and `skipAlerts()` to replace the alert rules with its own
notification.

## The crash dialog

`ket.showReportDialog()` opens a dialog that asks the user what happened and links the answer to the crash, as
feedback. Replace its look with the [UI Kit](ui-kit/README.md).

## Troubleshooting

| Symptom | Check |
|---|---|
| Nothing arrives | The key is a public key of the right environment; a Sentry DSN uses `/i/v1/sentry/<n>` and the `ket_pk_` key as its user. Look in **Ingestion warnings**. |
| Minified stack traces | The release of the crash matches the uploaded files, or the files carry debug ids (`--inject`). [`crashes.symbolicate`](../reference/api/crashes/crashes.symbolicate.md) retries one crash. |
| One bug, many issues | Add a fingerprint rule; mark framework frames `-app` so they do not split groups. |
| No alerts | The issue is `ignored`, the rule's filters do not match, the action fired within `action_interval_s`, or a `crash.report` script called `skipAlerts()`. |
| A resolved issue reopened | A crash arrived from a release newer than the one it was resolved in: a regression. |
