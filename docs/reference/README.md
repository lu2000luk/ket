# Reference

Exact facts: every Op, error code, permission, setting and file format. Start with
[App API conventions](conventions.md) for what all calls share. The [guides](../guides/README.md) explain how the
parts fit together.

Generated pages are committed and never edited by hand; CI fails when they are stale. The prose of errors,
permissions and environment variables lives in the generator (`mix ket.docs.gen`).

## Generated

- [REST API](api/README.md): one page per operation of `/api/v1/openapi.json` (`mix ket.docs.gen`)
- [MCP](mcp/README.md): toolsets, tools with their arguments, resources and prompts (`mix ket.docs.gen`)
- [Script API](scripts/README.md): `@ket/script-types` (`node scripts/docs/gen-script-ref.mjs`)
- [Hooks](hooks.md) (`mix ket.gen.hooks`), [webhook events](webhook-events.md) (`mix ket.gen.webhooks`),
  [AI parameters](ai-parameters.md) (`mix ket.gen.ai_params`)
- [Errors](errors.md): the error body, how to handle each group of codes, and every code with its status
- [Permissions](permissions.md): roles, keys, scopes, grants and every permission with the roles that hold it
- [Environment variables](env-vars.md): how to set them, secrets as files, stored settings, and every variable
- [`bill.toml`](bill-toml.md) key tables (`pnpm --filter @ket/setup-cli docs:gen`)
- `data/`: the JSON the docs site renders reference pages from: `mcp.json` (tools, resources, prompts and MCP
  goldens), `config.json`, `errors.json` (`mix ket.docs.gen`), `webhook-events.json` (`mix ket.gen.webhooks`),
  `script-api.json` (`pnpm docs:gen`), `bill.json` (`pnpm --filter @ket/setup-cli docs:gen`)

## Hand-written

- [App API conventions](conventions.md): credentials, URLs, paging, retries and idempotency, batches, rate limits,
  request ids, errors, confirmations and deprecations
- [KEX](kex.md): the expression language of flag rules, AI routing rules and request trace settings
- [`bill.toml`](bill-toml.md): the install file of `ket-setup` (prose; its key tables are generated)
- [`.ketbak`](backup-format.md): the backup container format, byte level, version rules and error codes
- UI Kit: [`ui.json`](ui-kit/ui-json.md), [`kit.json`](ui-kit/kit-json.md), [bindings](ui-kit/bindings.md), [`@ket/ui-kit`](ui-kit/ui-kit-api.md)
