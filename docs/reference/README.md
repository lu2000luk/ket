# Reference

Exact facts: every Op, error code, permission, setting and file format. Start with
[App API conventions](conventions.md) for what all calls share. The [guides](../guides/README.md) explain how the
parts fit together.

APIs:

- [App API conventions](conventions.md): credentials, URLs, paging, retries and idempotency, batches, rate limits,
  request ids, errors, confirmations and deprecations
- [REST API](api/README.md): one page per operation of `/api/v1/openapi.json`
- [MCP](mcp/README.md): toolsets, tools with their arguments, resources and prompts
- [Script API](scripts/README.md): the globals and types of `@ket/script-types`
- [Hooks](hooks.md): every hook, its deadline, result and allowed effects
- [Webhook events](webhook-events.md): every event with its scope and payload, and how to verify a delivery
- [AI parameters](ai-parameters.md): how requests are translated between formats, and the parameters each model takes
- [Errors](errors.md): the error body, how to handle each group of codes, and every code with its status
- [Permissions](permissions.md): roles, keys, scopes, grants and every permission with the roles that hold it

Configuration and formats:

- [Environment variables](env-vars.md): how to set them, secrets as files, stored settings, and every variable
- [`bill.toml`](bill-toml.md): the install file of `ket-setup`, with every key
- [KRM configuration](krm-config.md): every key of a resource monitor's configuration
- [KRM metrics](krm-metrics.md): every metric the resource monitor reports, with units, labels and defaults
- [KEX](kex.md): the expression language of flag rules, AI routing rules and request trace settings
- [`.ketbak`](backup-format.md): the backup container format, byte level, version rules and error codes
- [`ui.json`](ui-kit/ui-json.md): the manifest of a UI Kit item
- [`kit.json`](ui-kit/kit-json.md): the manifest of a survey input kit
- [UI Kit bindings](ui-kit/bindings.md): which item serves a slot in an environment
- [`@ket/ui-kit`](ui-kit/ui-kit-api.md): the runtime and types every UI Kit item compiles against
