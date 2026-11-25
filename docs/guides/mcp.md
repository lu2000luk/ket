# Connecting MCP clients

Every Ket instance serves a Model Context Protocol server at `https://<your-ket-host>/mcp` (Streamable HTTP,
`POST` only). Its tools are Ket's operations, the same ones the app API (`/api/v1`) and the dashboard use, so a
model can do what your token allows and nothing else. Design: `docs/plan/07-ai-agent-and-mcp.md` §4.

## Tokens

Use a personal access token (`ket_pat_…`, Settings → Account → Tokens) or a service account token (`ket_sat_…`). The
token needs `mcp` in its surfaces and `mcp:connect` in its scopes or grants (every member role has it). App keys
(`ket_sk_`, `ket_pk_`) are refused. Narrow the token's grants to what the model should touch: tools outside them
are not listed, and a call that needs a missing scope is answered `403 insufficient_scope` naming it.

Changes to production environments, destructive and irreversible actions, and anything that sends data out of Ket
need a human approval: the tool answers `confirmation_required`.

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

`/mcp?profile=docs` serves the markdown docs bundled with this server version (`docs_search`, `docs_read`,
`docs_script_api`). With `KET_MCP_PUBLIC_DOCS=true` it needs no token (10 requests per second per IP);
`KET_MCP_PROFILE=docs-only` makes a node serve nothing else.

## Limits

20 requests per second per token (burst 60); over it the answer is `429` with `retry-after`.
