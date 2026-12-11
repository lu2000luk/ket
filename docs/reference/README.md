# API reference

The generated pages are committed and never edited by hand; CI fails when they are stale.

Generated:

- [REST API](api/README.md): one page per operation of `/api/v1/openapi.json` (`mix ket.docs.gen`)
- [MCP](mcp/README.md): toolsets, tools with their arguments, resources and prompts (`mix ket.docs.gen`)
- [Script API](scripts/README.md): `@ket/script-types` (`node scripts/docs/gen-script-ref.mjs`)
- [Hooks](hooks.md) (`mix ket.gen.hooks`), [webhook events](webhook-events.md) (`mix ket.gen.webhooks`),
  [AI parameters](ai-parameters.md) (`mix ket.gen.ai_params`)
- [Environment variables](env-vars.md), [errors](errors.md), [permissions](permissions.md) (`mix ket.docs.gen`)
- [`bill.toml`](bill-toml.md) key tables (`pnpm --filter @ket/setup-cli docs:gen`)
- `data/`: the JSON the docs site renders reference pages from: `mcp.json` (tools, resources, prompts and MCP
  goldens), `config.json`, `errors.json` (`mix ket.docs.gen`), `webhook-events.json` (`mix ket.gen.webhooks`),
  `script-api.json` (`pnpm docs:gen`), `bill.json` (`pnpm --filter @ket/setup-cli docs:gen`)

Hand-written:

- [`bill.toml`](bill-toml.md): the install file of `ket-setup` (prose; its key tables are generated)
- [`.ketbak`](backup-format.md): the backup container format, byte level, version rules and error codes
- UI Kit: [`ui.json`](ui-kit/ui-json.md), [`kit.json`](ui-kit/kit-json.md), [bindings](ui-kit/bindings.md), [`@ket/ui-kit`](ui-kit/ui-kit-api.md)
