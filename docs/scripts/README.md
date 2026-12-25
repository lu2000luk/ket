# Scripts

Concepts:

- [How scripts work](how-scripts-work.md): versions, deployments, environments and the runtime that runs your code
- [Hooks](hooks.md): sync and `.background` handlers, durable runs, ordering, fail modes and deadlines
- [Context and effects](context-and-effects.md): what `ctx` carries, what a hook returns and what it may change
- [Capabilities](capabilities.md): what a script declares it may touch, and who approves more
- [Delivery semantics](delivery-semantics.md): at-most-once, at-least-once and idempotent writes
- [Jobs and schedules](jobs-and-schedules.md): jobs, cron schedules, retries and dead letters
- [Config vars and secrets](config-and-secrets.md): per-environment settings and secret refs
- [npm packages and files](imports.md): imports through esm.sh, pinned per version, multi-file scripts
- [HTTP routes, computed values and incoming webhooks](endpoints.md): scripts as endpoints
- [Elixir hooks](elixir-hooks.md): hook modules compiled and loaded into the server
- [External scripts](external-scripts.md): hooks handled by n8n, Node-RED, Activepieces, Windmill or any HTTPS endpoint

Tasks:

- [Write a script](writing.md): the dashboard editor or a `ket/` folder in your repository
- [Test a script](testing.md): the Test panel, `scripts.test` and `@ket/script-test`
- [Develop locally](local-development.md): `ket dev` with a local runtime, live data and a debugger
- [Deploy a script](deploying.md): stable and canary, automatic rollback, deploys from CI
- [Deploy with git](git.md): the project repository, environment branches, branch flags and linked remotes
- [Run code once in the scratchpad](scratchpad.md): try code as yourself without saving it
- [Debug a script](debugging.md): invocations, logs, live tail, replay and circuit breakers
- [Limits](limits.md): deadlines, bridge calls, sizes and the network rules

Recipes:

- [Recipes](../recipes/README.md): complete, tested scripts to copy, and the identity verification guide

Reference:

- [Hook reference](../reference/hooks.md): every hook, its deadline, result and allowed effects
- [Script API](../reference/scripts/README.md): every global and helper of `@ket/script-types`
- [Connecting app databases](../admin/connectors.md): read your own Postgres, MySQL or Redis from scripts
- [Script resource limits](../hosting/script-limits.md): memory and CPU limits of the script runtime

When something goes wrong: [Troubleshooting](troubleshooting.md).
