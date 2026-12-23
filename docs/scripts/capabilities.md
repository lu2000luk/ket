# Capabilities

A script declares up front what it may touch. Ket checks every bridge call against that declaration, and a deploy
that asks for more than the script had needs a member who may grant it.

```ts
capabilities({
  kv: "write",                       // the User Store
  events: ["churn_risk"],            // the event names it may trigger
  connectors: { main: "read" },      // your Postgres connector "main", read-only
  ai: ["decide"],                    // utils.smartDecide
});
```

`capabilities(…)` is read once, when the version is built. A call outside it fails with `forbidden_capability` and
`details.capability` naming what is missing (for example `"events: churn"`).

## The list

| Capability | Values | Allows |
|---|---|---|
| `kv` | `"read"`, `"write"` | the User Store (`ctx.user.kv`) |
| `users` | `"read"`, `"write"` | user profiles, cohorts and event counts; `"write"` sets properties |
| `events` | a list of names, or `"*"` | `events.trigger` of those names |
| `connectors` | `{ name: "read" \| "write" }` | `utils.app.db(name)`: your own databases and HTTP APIs |
| `computed` | `"read"`, `"write"` | `computed.get`, `computed.set` |
| `jobs` | `true` | `jobs.enqueue` (the server answers `unavailable` today: see [Jobs](jobs-and-schedules.md#jobs)) |
| `ai` | `["decide", "complete", "prompts"]` | `utils.smartDecide`; model calls and `ctx.textModelInference`; saved prompts |
| `flags` | `"read"`, `"override"`, `"write"` | evaluate flags; set per-user overrides; change a flag's state (only flags that allow script control) |
| `offers` | `true` | grant and revoke offers |
| `journeys`, `messaging` | `true` | enroll users in journeys; transactional sends |
| `pii` | `true` | receive PII-tagged properties unmasked; `"pii": "full"` in an [external script](external-scripts.md#the-request) |
| `experiments`, `policies` | `"read"`, `"write"` | experiment results and actions; behavior policies |
| `insights` | `"read"` | run saved insights and dashboards |
| `notify` | a list of integration names, or `"*"` | `utils.notify` through those notification channels |
| `adSpend`, `annotations` | `"read"`, `"write"` | `utils.adSpend`, `utils.annotations` |
| `legal` | `"read"`, `"write"` | `utils.legal`: list legal documents and their status; issue one from a template, and send it for signature when a member approved that template for it |
| `metrics` | `"read"` | `utils.metrics` (resource monitor series) |
| `obs` | `"read"` | [`utils.obs`](../guides/opentelemetry.md#from-a-script): traces, logs and metrics of Ket and its federated sources; includes `metrics` |
| `ketPeers` | `{ name: "read" \| "write" }` | [`utils.ket.connect(name)`](../guides/ket-to-ket.md#use-it-from-a-script): another Ket instance; `"write"` adds Ops that change something there |
| `railway` | `"read"`, `"admin"` | `utils.railway` |
| `cloudflare` | `"read"`, `"admin"` | `utils.cloudflare`; `setWorkerExport` needs `"admin"` |

Hosts and secrets are not capabilities: a script may call any host and read any secret of its project. The
project's [egress settings](limits.md#network) can narrow the hosts.

A script that declares nothing can still log, read `ctx`, read config vars and secrets, and call `fetch`.

## Every capability at once

```ts
capabilities("all");
```

`"all"` grants every capability at its widest level, except `railway` and `cloudflare`, which get `read` (`admin` must be named), including capabilities later Ket versions add. The deploy diff
shows it as "all capabilities (current and future)", and the script list tags such scripts. Use it for admin
utilities, not for scripts an agent writes.

## The hook still decides

A capability is necessary, not sufficient: each hook variant has its own allowlist of bridge calls. A sync
request-path hook may not change a flag's state, a hook with cached results may only read, and a scratch run is
read-only unless you allow writes. The error says which rule refused the call.

## Approving new capabilities

The deploy compares the new version's capabilities with what the script was granted in that environment:

- **Fewer or the same**: no approval needed.
- **More**: the deploying member needs `scripts:grant` (project admins, organization owners and admins have it).
  Without it the deploy is refused (`forbidden`) with `details.capabilities` listing the additions. The agent and MCP
  clients always get `confirmation_required`, so a person confirms.
- In a protected environment, or through a git push without the permission, the deploy becomes a deploy request
  whose approver needs `scripts:grant` too.

The deploy dialog lists the additions ("+ connectors.main: write, + ai: decide"); the version page shows them under
**Needs scripts:grant**.

## What each capability means for API permissions

When a script calls an operation through the bridge it acts as the script, but the capability maps to the same
permission a member or key would need: `events` to `events:write`, `connectors` to `connectors:read|write`,
`ai: ["decide"]` to `ai:read`, `ai: ["complete"]` to `ai:write`, `jobs` to `jobs:write`, `offers` to
`offers:write`, `ketPeers` to `integrations:read|write`, `obs` to `analytics:read`, `journeys` and `messaging` to `messaging:send`, `pii` to `pii:read`. Writes a script makes on a
member's behalf (flag state, user properties) are audited as the script, on behalf of the member who deployed it.

## Next

- [Limits](limits.md): what each invocation may do.
- [Deploy a script](deploying.md): the deploy diff and approvals.
