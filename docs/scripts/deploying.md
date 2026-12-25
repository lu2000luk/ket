# Deploy a script

A deploy makes one version of a script run in one environment. Saving or pushing only builds versions; nothing
runs until a deploy.

```sh
npx ket scripts deploy welcome --env production --canary 10 --wait
```

```text
welcome: scv_… (#8) ready
welcome: deployed scv_… to production as dpl_… (canary 10 %, active)
welcome: dpl_… is healthy
```

## Deploy from the dashboard

1. Open the script and press **Deploy** (in the editor, or on a version in the **Versions** tab).
2. Pick the **Environment** and the **Track**:
   - **Stable**: every invocation runs the new version.
   - **Canary**: a **Share (%)** of users runs it; **Steps (%)** and **Step every (s)** raise the share
     automatically while it stays healthy.
3. Write a **Reason** (kept on the deployment and in the audit log).
4. Review the capability diff. "This deploy adds capabilities (needs scripts:grant)" lists what the new version asks
   for beyond what the environment granted; see [Capabilities](capabilities.md#approving-new-capabilities).
5. **Deploy to &lt;env&gt;**. Production asks you to tick "I understand this deploys to production".

From the editor, Deploy builds the code first, then deploys it, and commits it to the environment's branch in the
project's git repository. A protected environment answers "Deploy waits for approval": a second member approves
the [deploy request](git.md#protected-environments-and-deploy-requests).

The **Deployments** tab shows what is **Serving in &lt;env&gt;** and the history of every deploy, rollback and
canary step, with who did it, why and who approved it.

## Deploy from the CLI and CI

| Command | What it does |
|---|---|
| `ket scripts deploy <slug> --env <env>` | builds the working copy, then deploys it stable |
| `… --version scv_…` | deploys an existing version instead |
| `… --version latest` | deploys the newest ready version |
| `… --canary 10` | deploys as a 10 % canary |
| `… --wait` | waits until the deployment is active on the nodes (up to 60 s, or `--wait-timeout <seconds>`); exits 1 if it was rolled back, quarantined or superseded |
| `… --message "<why>"` | the deploy reason |
| `ket scripts rollback <slug> --env <env> [--to scv_…]` | rolls back (below) |

In CI, set `KET_URL` (or `url` in `ket.config.ts`) and `KET_TOKEN` to a `ket_sat_` service key with
`scripts:deploy` on the environment. A deploy that adds capabilities also needs `scripts:grant`; without it the
deploy is refused with the list of additions, so add capabilities through a member's deploy first.

```yaml
- run: npx ket scripts test
  working-directory: ket
- run: npx ket scripts deploy welcome --env production --canary 10 --wait --message "${{ github.sha }}"
  working-directory: ket
  env:
    KET_TOKEN: ${{ secrets.KET_DEPLOY_KEY }}
```

## Deploy from the API

| Operation | What it does |
|---|---|
| [`scripts.deploy`](../reference/api/scripts/scripts.deploy.md) | `{version_id, track, rollout_bp, auto_rollback, reason}` |
| [`scripts.rollback`](../reference/api/scripts/scripts.rollback.md) | back to the previous version, or `to_version_id` |
| [`scripts.promote`](../reference/api/scripts/scripts.promote.md) | promote the canary, or set its share (`rollout_bp` below 10000) |
| [`scripts.pause`](../reference/api/scripts/scripts.pause.md), [`scripts.resume`](../reference/api/scripts/scripts.resume.md) | stop and restart a track |
| [`scripts.canary_status`](../reference/api/scripts/scripts.canary_status.md) | the canary against stable, and what the monitor does next |
| [`script_deployments.list`](../reference/api/scripts/script_deployments.list.md) | the environment's deploy history |

`rollout_bp` is in basis points: 1000 is 10 %. The agent and MCP clients get `confirmation_required` for deploys to
production, so a person confirms them.

## What a deploy does

1. **Checks** that you hold `scripts:deploy` on the environment, and `scripts:grant` when the version asks for new
   capabilities.
2. **Waits for approval** when the environment is protected: the deploy becomes a request.
3. **Writes** the deployment and a commit on `env/<env>` in one transaction, and updates the version's cron
   schedules.
4. **Reloads** the environment's hook registry on every node and preloads the version on the script runtime.

Invocations already running finish on the old version; new ones use the new version. No invocation ever mixes
two versions. The deploy answers when the registry is live on every connected node.

## Canaries

A canary runs the new version for a share of users while the stable version serves everyone else.

- **Sticky per user.** Ket hashes the environment, the script and the user (or anonymous id, or trigger id) into
  10,000 buckets; a user stays on the same version for the whole canary.
- **Hooks only the canary registers** do not run until it is promoted.
- **A stable deploy** of the same script ends its live canary.

### Automatic rollback and steps

Every 30 seconds the canary monitor compares the canary with stable over the last 10 minutes (or since the canary
started):

| Verdict | When |
|---|---|
| **roll back** | the canary's error rate is above `max(stable × max_error_rate_x, stable + 1 %)`, or its p99 is above `stable p99 × p99_x` (and more than `p99_floor_us` slower) |
| **hold** | fewer than `min_invocations` canary invocations, or healthy and waiting for the next step |
| **step** | healthy, `step_every_s` passed: raise the share to the next of `steps` |
| **promote** | healthy at the last step (or a step of 100 %): the canary becomes stable |

| Policy field (`auto_rollback`) | Default |
|---|---|
| `enabled` | `true` |
| `max_error_rate_x` | 2 |
| `min_invocations` | 200 |
| `p99_x` | 2 |
| `p99_floor_us` | 1000 |
| `steps` | `[]` (no automatic steps: promote by hand) |
| `step_every_s` | 600 |

A canary nobody calls never reaches `min_invocations`, so it holds and is never promoted automatically. With no
stable traffic the error limit is 1 %.

The canary card on the **Deployments** tab shows both versions side by side (invocations, error rate, p99), the
next verdict, **Set share**, **Promote to 100 %** and **Roll back canary**. Each verdict sends a webhook event
(`script.canary_rolled_back`, `script.canary_stepped`, `script.canary_promoted`) and is audited as `system`.

## Rollbacks

A rollback is a new stable deployment of an older version: nothing is rebuilt, and the old version serves again
as soon as the registry reloads.

- **Deployments → Roll back stable** returns to the version the current one replaced.
- **Versions → Roll back to this** picks any ready version.
- `ket scripts rollback <slug> --env <env> --to scv_…` does the same from the terminal.

## Pause, resume and quarantine

**Pause** stops a track's hooks in the environment: a paused canary leaves everyone on stable, a paused stable
leaves only the canary. **Resume** starts it again.

Ket pauses a version on its own when the runtime had to kill its process three times within ten minutes (an
endless loop, a handler stuck past its deadline). The deployment shows **quarantined**, an audit row and the
`script.quarantined` webhook event name it. Fix the code and deploy a new version, or **Resume** to try the same
version again.

## Next

- [Deploy with git](git.md): deploys as pushes, protected environments and branch flags.
- [Debug a script](debugging.md): what to look at after a deploy.
