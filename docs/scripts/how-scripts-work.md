# How scripts work

A script is TypeScript or JavaScript that runs inside Ket, next to your data. It registers **hooks**: functions
Ket calls when something happens, such as an event, an AI request, a crash, a schedule or an HTTP request.

```ts
capabilities({ kv: "write" });

events.event("signup").trigger = async (ctx) => {
  if (!ctx.user) return;
  await ctx.user.kv.set("welcomed", true);
};
```

This page explains the pieces around that code: projects and environments, versions, deployments and the runtime.

## Scripts, versions and deployments

| Thing | Id | What it is |
|---|---|---|
| Script | `scr_…` | A named unit of code in a project, with a slug such as `welcome`. It has a runtime: JavaScript/TypeScript, Elixir, or [external](external-scripts.md) (a workflow in another tool). |
| Version | `scv_…` | One build of the script's files. Immutable: its code and its npm packages never change after it is ready. |
| Deployment | `dpl_…` | A version running in one environment, on the `stable` track or as a `canary` for a share of users. |
| Invocation | `inv_…` | One call of one hook handler, with its logs, result, effects and timing. |

Scripts belong to a **project**. Versions are shared by all environments of the project. A deployment is per
**environment**, so `dev` can run version 7 while `production` still runs version 5. Secrets and config vars have
a value per environment, so the same version reads staging values in staging and production values in production.

Saving in the editor builds a new version. Only a deploy makes a version run. A rollback is a new deployment of an
older version; nothing is rebuilt.

## What happens when you save

Ket builds every version on the server, from source, the same way for every authoring path: the dashboard editor,
the `ket` CLI, a git push and the agent.

1. **Packages.** Bare imports such as `import { z } from "zod"` are resolved through esm.sh and pinned. See
   [npm packages and files](imports.md).
2. **Bundle.** esbuild bundles the files into one module.
3. **Type-check.** The TypeScript checker runs against the script API types. Type errors are warnings unless the
   project requires a clean type-check.
4. **Manifest.** Ket loads the bundle in a sandbox and records which hooks it registers, with their options, and
   what `capabilities(…)` it declares. A registration of an unknown hook, or a bad option, fails the build.

A version is then `ready` (or `failed`, with diagnostics). The version page lists its hooks, capabilities,
schedules and pinned packages, and compares any two versions.

## What happens when you deploy

1. Ket compares the version's capabilities with what this script was granted in the environment. New ones need a
   member with `scripts:grant`; see [Capabilities](capabilities.md).
2. A protected environment turns the deploy into a deploy request that a second member approves; see
   [Deploy with git](git.md#protected-environments-and-deploy-requests).
3. The deployment is written and every node reloads the environment's hook registry. Invocations already running
   finish on the old version; new ones use the new one.

Details, canaries and rollbacks: [Deploy a script](deploying.md).

## The runtime

Scripts run in [workerd](https://github.com/cloudflare/workerd), the open-source runtime behind Cloudflare
Workers, in processes Ket starts and watches. Each deployed version gets its own V8 isolate per environment, so
module-level variables never carry data from staging into production.

Code never talks to the network or the database directly. Every call to Ket data (User Store, events, flags,
connectors, `fetch`) goes through the **bridge**, a local channel back to the Ket server. The bridge checks the
call against the script's capabilities and the hook's rules, counts it against the invocation's
[limits](limits.md), and records it as a span in the invocation's trace.

A script that loops forever is stopped at its deadline. A version that keeps getting killed is **quarantined**:
paused until a member resumes it.

## Trust model

Ket is self-hosted with one owner. Script authors and dashboard members are trusted admins: scripts and Elixir
hooks can do anything Ket's own code can do on that server. Capabilities, limits and quarantine stop accidents and
make agent-written changes reviewable; they are not a sandbox between tenants. Protect admin accounts with SSO or
two-factor sign-in; every deploy is audited.

The end users of your app are a different matter: they are never trusted. A public key in a browser can claim any
user id, which is why hooks get [`ctx.user.verified`](../recipes/identity-verification/README.md).

## Every feature is also an API

Every script feature is an operation in Ket's operation registry, so the REST API, the MCP server and the agent can
do the same: create versions (`script_versions.create`), deploy (`scripts.deploy`), test (`scripts.test`), read
invocations (`script_invocations.list`). Reading user state, triggering events or setting computed values from your
own backend uses the same operations with a secret key. The [API reference](../reference/README.md) lists them.

## Next

- [Hooks](hooks.md): sync and `.background`, and what each hook waits for.
- [Write a script](writing.md): the editor and the CLI layout.
