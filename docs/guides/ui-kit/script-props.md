# Script-driven props

An item with `"props": "script"` in its `ui.json` gets its props from a script when it is about to show: copy for the
user ("You have 3 unused seats"), an offer, the user's plan. The boot payload stays small, and the hook only ever
sees the requesting user.

```json
// ui/in_app/seats/ui.json
{
  "kind": "in_app",
  "props": "script",
  "props_schema": {
    "type": "object",
    "properties": { "unused": { "type": "integer", "minimum": 0 }, "plan": { "type": "string" } },
    "additionalProperties": false
  }
}
```

The script registers the provider hook `ui.props:<item path>` with `ui.item(path).props`:

```ts
ui.item("ui/in_app/seats").props = async (ctx) => {
  if (!ctx.user) return undefined; // the static props stand
  const plan = String(ctx.user.props.plan ?? "free");
  return { plan, unused: plan === "team" ? 3 : 0 };
};
```

- The ctx holds the user (`ctx.user`, only the requesting one), `ctx.item` (`id`, `path`, `kind`, `version`,
  `variant`), `ctx.slot`, `ctx.props` (the static props of the item or its variant), `ctx.locale` and
  `ctx.context` (device, app, geo, request).
- The hook runs on the request path: 200 ms by default, 1 s at most, one handler picked. It fails open: on an error,
  a timeout, `undefined` or an invalid result the static props stand.
- An object result is merged over the static props. It must fit 64 KiB and match `props_schema` (the flag-schema
  subset; a schema outside it refuses the push). `props: "script"` without a schema compiles with a warning, and
  results are then not validated.

## On the wire

The SDK calls `POST /f/v1/ui/props` `{slot, context?, ui_preview?}` beside the item's files when the descriptor says
`props: "script"`, and waits `ui.propsTimeoutMs` (1.5 s) before using the static props. The answer is
`{props, source: "script" | "static", reason?}`; `reason` is one of `no_handler`, `undefined`, `failed`,
`invalid_props` or `too_large`. Precedence on the client: the props the caller passes to `ket.ui.show`, then the
script props, then the static ones.

## Testing the hook

ui_kit.props (`ui:read`, `POST /api/v1/environments/<env_id>/ui-kit/props`) runs the same resolution for a context
you choose, with secret-key semantics, and returns the props, their source and the reason. The hook's test input is
`{slot, context}`, e.g. `{"slot": "in_app", "context": {"user": {"appId": "user-42"}, "locale": "en"}}`.
