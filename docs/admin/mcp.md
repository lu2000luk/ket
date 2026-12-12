<!-- ket: aliases=guides/mcp.md -->
# Connecting MCP clients

Every Ket instance serves a Model Context Protocol server at `https://<your-ket-host>/mcp` (Streamable HTTP,
`POST` only). Its tools are Ket's operations, the same ones the app API (`/api/v1`) and the dashboard use, so a
model can do what your token allows and nothing else. Design: `docs/plan/07-ai-agent-and-mcp.md` §4.

## Signing in

Clients that support MCP authorization (OAuth 2.1) need no token: add `https://<your-ket-host>/mcp` and the client
opens Ket in your browser. You sign in, pick the organization, optionally limit the app to some environments or to
read-only, and allow it. The consent screen shows the app's host first: an app whose id is a URL (a Client ID
Metadata Document) is identified by that domain; a self-registered app is marked as such, so only continue if you
started the connection yourself. The client starts with read scopes; when a tool needs more (for example
`projects:admin`), Ket answers `403 insufficient_scope` and the client asks you again for the wider scope.

Access tokens last an hour, refresh tokens 30 days and rotate on every use (a refresh token used twice disconnects
the app). Tokens only work on `/mcp`. Revoke an app in Settings → MCP; admins see every member's apps there and can
restrict the client hosts the org accepts. Ket's own CLI is the built-in client `ket-cli`. Discovery documents:
`/.well-known/oauth-protected-resource/mcp` and `/.well-known/oauth-authorization-server`.

## Tokens

Instead of OAuth, use a personal access token (`ket_pat_…`, Settings → Account → Tokens) or a service account token (`ket_sat_…`). The
token needs `mcp` in its surfaces and `mcp:connect` in its scopes or grants (every member role has it). App keys
(`ket_sk_`, `ket_pk_`) are refused. Narrow the token's grants to what the model should touch: tools outside them
are not listed, and a call that needs a missing scope is answered `403 insufficient_scope` naming it.

## Confirmations

Changes to production environments, destructive and irreversible actions, and anything that sends data out of Ket
need a human. The model never approves anything itself:

- A client that supports form elicitation shows a confirm dialog with the change (and its preview when the
  operation has a dry run); accepting runs that exact call once.
- For data leaving Ket, irreversible changes, and every change when Settings → MCP sets the confirmation mode to
  strict, the client opens an approval page on your Ket (`/approve/prp_…`); after you approve, the client's next
  try runs it. On a protected production environment a second member approves.
- Other clients get `confirmation_required` with `approve_url`; approve there, then call the tool again with
  `confirmation_id` set to the `proposal_id`.

Proposals expire after 10 minutes; an approved one must be used within 10 minutes too.

## Clients

Claude Code:

```sh
claude mcp add --transport http ket https://<your-ket-host>/mcp --header "Authorization: Bearer ket_pat_..."
```

Cursor, VS Code and other clients with a JSON config:

```json
{
  "mcpServers": {
    "ket": {
      "url": "https://<your-ket-host>/mcp",
      "headers": { "Authorization": "Bearer ket_pat_..." }
    }
  }
}
```

Clients that only speak stdio run the bridge in `@ket/cli` (it uses `ket login` or `KET_TOKEN`):

```json
{
  "mcpServers": {
    "ket": { "command": "npx", "args": ["@ket/cli", "mcp", "--url", "https://<your-ket-host>"] }
  }
}
```

Both MCP revisions work: 2026-07-28 (stateless) and 2025-11-25 / 2025-06-18 (with `initialize`).

## Choosing tools

| Query parameter | Effect |
|---|---|
| (none) | the core tools: projects, environments, insights, SQL, events, users, issues, flags, scripts, AI spend, docs and the meta-tools |
| `?toolsets=all` | every tool the token reaches |
| `?toolsets=flags,core` | every tool of the named toolsets (`core` = the core set) |
| `?read_only=1` | read tools only (also enforced on calls) |
| `?profile=docs` | only the docs tools and `ket://docs/*` resources |

With the core set, `ops_search` finds any other tool, `ops_describe` shows its input schema and `ops_call` runs it.
The bridge takes the same options: `ket mcp --toolsets all --read-only`.

## Resources and prompts

Resources: `ket://projects` (your projects and environment ids), `ket://script-types/index.d.ts` (the script API),
`ket://docs/llms.txt` and `ket://docs/<path>` (these docs), and templates such as `ket://env/{env_id}/flags` and
`ket://env/{env_id}/schema`. Prompts: `investigate_metric_change`, `investigate_issue`, `write_script`,
`build_dashboard`, `plan_flag_rollout`, `audit_tracking_plan`, `review_ai_costs`, `handle_data_request`,
`weekly_review`.

## Docs only

`/mcp?profile=docs` serves this server's docs (`docs_search`, `docs_read`, `docs_sections`,
`docs_script_api`, `ops_describe`). With `KET_MCP_PUBLIC_DOCS=true` the four docs tools need no token (10 requests per
second per IP) and always answer from the server's local docs; `KET_MCP_PROFILE=docs-only` makes a node serve nothing
else. Where the agent's docs come from is in [Docs on your instance](self-hosting/docs.md#the-agents-docs).

The docs site has its own docs MCP at `<docs site>/mcp` (for example `https://<host>/docs/mcp` when Ket runs the
docs container): the same five tools, each taking a `version`,
no token, 10 requests per second per client address. Its pages also answer as markdown at their URL plus `.md`, and
`<docs site>/llms.txt` lists them; the "Copy page" menu on every page has the client configs under "Connect to MCP".

## Limits

20 requests per second per token (burst 60); over it the answer is `429` with `retry-after`. Client registration
allows 10 an hour per IP, the token endpoint 30 requests a minute per client.
