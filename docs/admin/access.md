# How access works

Every call to Ket, from the dashboard, the API, MCP, a script or the agent, runs one check: does this caller hold
this permission on this resource? This page explains the parts of that check: organizations, projects and
environments, the callers, roles and permissions, and how keys narrow them.

## Organizations, projects, environments

```text
organization  (acme)              members, roles, SSO, keys, audit log, integrations
└── project   (shop)              flags, scripts, insights, events …
    ├── environment  (dev)        its own data, keys and deploys
    └── environment  (prod)
```

- An **organization** holds the members, their roles, single sign-on, API keys, the audit log and org-wide
  integrations. A self-hosted install usually has one.
- A **project** is one product. Flags, scripts, insights and their settings belong to a project.
- An **environment** (`dev`, `staging`, `prod`, …) holds data. Events, users and deploys never cross
  environments. Public and secret keys belong to one environment.

A new project gets the environments `dev` and `prod` unless you name others (`projects.create`).
[Environments and approvals](environments.md) covers kinds, protection and approvals.

## Who calls

| Caller | How it signs in | What it can do |
|---|---|---|
| Member in the dashboard | password (with two-factor) or SSO | its roles |
| Personal token `ket_pat_` | `Authorization: Bearer` | its member's roles, narrowed by the token's grants |
| Service account `ket_sat_` | `Authorization: Bearer` | its grants only |
| Secret key `ket_sk_` | `Authorization: Bearer` | every Op of its environment and project that is not org-level, narrowed by grants |
| Public key `ket_pk_` | SDKs | ingest, client-safe flags and the other edge endpoints; no Ops |
| MCP client | OAuth (`ket_mcp_`) or a token | the member who connected it, narrowed by the scopes granted |
| The agent | a run token `ket_agt_` per run | the member who started the run |
| A script | none: it runs inside Ket | the capabilities its deployment was granted |

[API keys and tokens](keys.md) lists every kind with its limits.

## Roles

A member has one **org role** and any number of **project roles**, one per project. Its permissions are the
union of both.

| Role | Level | Grants |
|---|---|---|
| `owner` | org | everything; only owners make or remove owners |
| `admin` | org | everything |
| `member` | org | nothing by itself: access comes from project roles |
| `viewer` | org | read access to every project |
| `project_admin` | project | everything in the project, including its keys, secrets, backups, compliance and DSR |
| `developer` | project | read, write and deploy; no delete; no project settings, keys, secrets, compliance, DSR or backups; no UI Kit deploys |
| `analyst` | project | read, plus running experiments (`experiments:write`) |
| `viewer` | project | read |

Every role may connect an MCP client (`mcp:connect`). What a connected client then does is checked per tool
against the member's roles.

Some permissions are **org-level**: only the org roles `owner` and `admin` grant them. They are members
(`members:*`), the instance (`instance:*`, `instance:admin`), the audit log (`audit:*`) and
`compliance:admin`. A `project_admin` cannot manage members or read the audit log.

There are no custom roles. Use project roles for people and grants for keys.

## Permissions

A permission is `<resource>:<action>`, for example `flags:write`. The actions are ordered: `admin` covers
`delete`, `delete` covers `write`, `write` covers `read`. For `scripts`, `flags` and `ui`, `deploy` also covers
`write`. `<resource>:*` means `admin` on that resource.

Some permissions stand alone: `pii:read`, `data:export`, `members:manage`, `secrets:reveal`, `scripts:grant`,
`ai:debug`, `messaging:send`, `audiences:sync`, `instance:admin`, `mcp:connect` and `dashboards:share`.

Every Op names the one permission it needs. The [permissions reference](../reference/permissions.md) lists each
permission, which roles grant it and how many Ops need it. Each Op page in the
[API reference](../reference/api/README.md) shows its permission.

## Grants narrow a key

Personal tokens, service accounts and secret keys can carry **grants**. A grant says what, where and, optionally,
which names:

```json
{ "perm": "flags:write", "envs": ["env_01h455vb4pex5vsknk084sn02q"], "match": { "flag": "checkout-*" } }
```

- **What:** a permission (`perm`) or a role (`role`, for example `developer`).
- **Where:** environments (`envs`), projects (`projects`), or `"*"` for every project of the org.
- **Which names (optional):** `match` limits the grant to flag keys, script slugs, git branches, insights or
  dashboards whose name matches a pattern. `*` is the only wildcard.

A key with grants can do only what one of its grants covers. A personal token can never exceed its member's
roles: the check takes the member's roles and the token's grants, and both must allow the call. A service
account has no roles: its grants are all it has.

## The check, step by step

Ket allows a call when all of these hold:

1. The permission exists and the resource is in the caller's organization. Ket reads the organization, project
   and environment from the stored records, never from the request.
2. The caller's scopes cover the permission.
3. The caller's environment restriction, if any, contains the resource.
4. The caller's grants, if it has any, cover the permission, the place and the name.
5. The caller's kind grants it: a member's roles, a secret key's environment, a service account's grants.

The same check runs on every surface, so a key that cannot change a flag over REST cannot change it over MCP or
`git push` either. [`keys.check`](keys.md#check-what-a-key-can-do) runs it for a key without calling anything.

## Confirmations for models

Changes made by the agent or over MCP (with any token) can stop for a human. An Op whose confirmation is
`always`, a destructive, egress or irreversible Op, and any write in an environment with `confirm_changes` on
answers `confirmation_required` until a person confirms. REST calls and the dashboard do not ask. [Connecting MCP clients](mcp.md#confirmations) explains the modes.

## Who is an instance admin

The org's `owner` and `admin` members hold `instance:admin`. They see **Instance admin** in the sidebar: health,
alerts, job queues, requests, network, backups and [instance settings](instance-settings.md). On a server with
several organizations, every org's owners and admins are instance admins of the same server.
