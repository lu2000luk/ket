References. The generated ones are committed and never edited by hand; CI fails when they are stale.

Generated:

- [REST API](api/README.md): one page per operation of `/api/v1/openapi.json` (`mix ket.docs.gen`)
- [MCP](mcp/README.md): toolsets, tools with their arguments, resources and prompts (`mix ket.docs.gen`)
- [Script API](scripts/README.md): `@ket/script-types` (`node scripts/docs/gen-script-ref.mjs`)
- [Hooks](hooks.md) (`mix ket.gen.hooks`), [webhook events](webhook-events.md) (`mix ket.gen.webhooks`),
  [AI parameters](ai-parameters.md) (`mix ket.gen.ai_params`)

Hand-written:

- [`bill.toml`](bill-toml.md): the install file of `ket-setup`
- [`.ketbak`](backup-format.md): the backup container format, byte level, version rules and error codes
- UI Kit: [`ui.json`](ui-kit/ui-json.md), [`kit.json`](ui-kit/kit-json.md), [bindings](ui-kit/bindings.md), [`@ket/ui-kit`](ui-kit/ui-kit-api.md)
