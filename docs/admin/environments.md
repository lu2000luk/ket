# Environments and approvals

Projects split into environments, and each environment decides how careful Ket is with it. This page creates
projects and environments, sets their behaviour, and turns on approvals so that a second member signs off on
deploys and flag changes.

## Create a project

Org owners and admins create projects. `projects.create` makes the project and its environments in one step:
`dev` and `prod` unless you list others.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/projects \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{
    "slug": "shop",
    "name": "Shop",
    "timezone": "Europe/Rome",
    "environments": [
      {"slug": "dev", "name": "Development", "kind": "development"},
      {"slug": "staging", "name": "Staging", "kind": "staging"},
      {"slug": "prod", "name": "Production", "kind": "production"}
    ]
  }'
```

- The slug uses lowercase letters, digits and dashes. It never changes: it is part of the git clone URL.
- `timezone` (an IANA zone, default `UTC`) sets day and week boundaries in insights. `projects.update` changes it
  and the name later.
- On the server, `ket-entry admin create <email> --project shop` also creates a project (with `dev` and `prod`)
  when it is missing.

## Add an environment

Project admins add environments from the project's **Settings → Environments**, or with `environments.create`:

```sh
curl -X POST https://ket.example.com/api/v1/projects/<project_id>/environments \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"slug": "qa", "name": "QA", "kind": "staging"}'
```

Data never crosses environments: each has its own events, users, keys and deploys.

## Kinds and behaviour

The kind (`production`, `staging`, `development` or `custom`) sets six behaviour switches. Production turns the
strict side on; every other kind starts relaxed. Set a switch yourself to override the kind.

| Switch | Production | Others | When on |
|---|---|---|---|
| `confirm_changes` | on | off | the agent and MCP clients confirm every change; the agent in auto mode proposes instead of applying; scratchpad runs that write need `--confirm`; the dashboard asks before deploys, promotions and flag changes |
| `production_warnings` | on | off | the dashboard and MCP confirmations mark the environment as production |
| `agent_auto_mode` | off | on | the agent may run in auto mode, without an approval per change |
| `deploy_elsewhere_first` | on | off | the agent deploys a version here only after it ran in a non-production environment |
| `bridge_read_only` | on | off | the local dev bridge (`ket dev`) only reads |
| `lock_secret_redaction` | on | off | PII redaction of secrets cannot be turned off |

```sh
curl -X PATCH https://ket.example.com/api/v1/environments/<env_id> \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"kind": "production", "behaviour": {"agent_auto_mode": true}}'
```

`null` for a switch returns it to the kind's value. Changing the kind moves every switch you did not set. The
same Op changes the name and `retention_days`, the days raw events are kept; a shorter retention drops older data
at the next cleanup, and the dashboard asks first. The slug never changes.

## Approvals

Protection makes changes in one environment wait for a second member. Turn it on in the environment's
**Protection** section, or with `environments.protection_update`:

```sh
curl -X PUT https://ket.example.com/api/v1/environments/<env_id>/protection \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"require_approval": ["scripts:deploy", "flags:write"]}'
```

| Listed permission | What waits | Where it waits |
|---|---|---|
| `scripts:deploy` | every deploy: dashboard and API deploys, pushes to the `env/<env>` branch, promotions | a deploy request |
| `flags:write` | flag state changes: updates, turning a flag on, copying state, restoring a revision, uploaded targets, rollout plans, scheduled changes | an approval request |
| `ui:deploy` | UI Kit binds and unbinds, and env-branch pushes that change UI items | a deploy request or an approval request |

`"require_approval": []` turns protection off. The dashboard offers the first two; set `ui:deploy` over the API.

### Deciding a request

- A pending flag change shows on the flag's **Approvals** tab; deploys show under **Deploy requests**.
- Only a member in a dashboard session decides, never a token, an MCP client or the agent. The approver must be
  someone other than the requester and hold the request's permission. A deploy that adds script capabilities
  also needs `scripts:grant`.
- Approving runs the change as the approver, on behalf of the requester. The request becomes `applied`, or
  `failed` with the reason: for example, the flag changed since the request (`force` runs it anyway) or a script
  was deployed differently since.
- Rejecting changes nothing. The requester may reject its own request to withdraw it.
- The kill switch never waits: turning a flag off applies at once.

Deploy requests also appear without protection when a deploy adds capabilities its author may not grant.

Over the API: `approval_requests.list|get|approve|reject` per environment, `deploy_requests.list|get` per project
and `deploy_requests.approve|reject` per environment. A deploy request records the commit, each script's change
and the capability diff the approver grants.

## Maintenance mode

`maintenance.set` with `scope: "env"` pauses one environment: requests with its keys and its Ops answer `503`.
The instance-wide mode is in [Instance settings](instance-settings.md#maintenance-mode).
