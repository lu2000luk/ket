# @ket/flags-core

KIR evaluator, flag evaluator and bucketing hash for Ket feature flags (docs/plan/05-flags-targeting-marketing.md §3.6–3.7, §4).
Zero dependencies, ESM. Server SDKs use it for local evaluation; the browser SDK never receives rules (§0 F3).
KEX is compiled on the server (`flags.validate_expression`, `Ket.Flags.Expr`); this package only evaluates KIR.

```ts
import { evalCondition, load, bucket } from "@ket/flags-core";

const loaded = load({ regex: { x0: "^[0-9A-Z_a-z.]+@acme\.com$" } }); // once per payload
evalCondition(["re", ["v", "user.props.email"], "x0"], { user: { props: { email: "a@acme.com" } } }, loaded);
// → { ok: true, value: true }; any runtime error → { ok: false, error } and the rule does not match (OD-47)
```

Flags (§4.4): `loadFlags(payload)` once per `/f/v1/rules` payload, then
`evaluateFlag(loaded, key, ctx, { default?, type?, now? })` or `evaluateAllFlags(loaded, ctx)`; results carry the
§4.4 fields plus what an exposure needs (`flagId`, `experimentId`, `unit`, `track`).

`evalCondition(node, ctx, loaded?, { now?, unit? })` never throws; `evaluate()` returns the raw value and throws
`KexError`. Semantics and the wire format: `packages/flag-vectors/README.md`. `pnpm test` runs those vectors.
