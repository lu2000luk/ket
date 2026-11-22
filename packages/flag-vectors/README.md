# flag-vectors

Language-neutral conformance vectors for Ket flag evaluation (docs/plan/05-flags-targeting-marketing.md §3.8). The
Elixir server (`server/test/ket/flags/vectors_test.exs`) and every SDK evaluator (`packages/flags-core` for JS, later
Go, Kotlin/JVM, Python, Elixir SDK) must pass every vector. A change to KEX or KIR semantics is a change to these
files first.

| File | Contents |
|---|---|
| `hash.json` | MurmurHash3 x86_32 and bucket vectors (§4.1) |
| `kex.json` | KEX source → KIR, and KIR + context → result |
| `flags.json` | flag payload (§4.3) + context → evaluation result (§4.4) |

## hash.json

```json
{"murmur3": [{"input": "hello", "h": 613153351}],
 "bucket":  [{"salt": "k7Qz2mPa", "purpose": "r", "unit": "user-42", "input": "ket1.k7Qz2mPa.r.user-42", "h": 3966519986, "bucket": 92352}]}
```

`h = murmur3_x86_32(utf8(input), seed 0)` as an unsigned 32-bit integer; `bucket = floor(h * 100000 / 2^32)` with
`input = "ket1." + salt + "." + purpose + "." + unit`. Inputs cover every tail length (0–3 bytes past a block) and
multi-byte UTF-8.

## kex.json

```json
{
  "version": 1,
  "now": 1800000000000,
  "contexts": {"u": {"user": {"props": {"plan": "free"}}}},
  "cases": [
    {"name": "eq string", "source": "user.props.plan == 'free'", "kir": ["==", ["v", "user.props.plan"], "free"],
     "context": "u", "expect": true}
  ],
  "serverCases": [],
  "compileErrors": [{"source": "1 == 'a'", "line": 1, "col": 3, "message": "can never be equal"}]
}
```

Run each entry of `cases`: build the payload from `payload` (optional: `sets`, `regex`, `segments`), evaluate `kir`
against `contexts[context]` with `now()` = the top-level `now` and the bucketing unit = `unit` (absent = no unit).
The result is `true`/`false` when the value is a bool, `"error"` on any runtime error or a non-bool result. It
must equal `expect`.

- `source` is informative for SDKs (they never compile KEX); the server checks that compiling it yields exactly
  `kir` and `payload.regex`, and that its locality is `local`.
- `serverCases` hold `srv` nodes (geo, KV, cohorts, request…) that only Ket evaluates; SDKs skip them.
- `rejects` (`{name, kir, payload?}`) are trees the loader must refuse (Elixir `KIR.load`, JS `load` + `validate`) even when the bad part is never evaluated.
- `compileErrors` are server-only: compiling `source` fails at `line`/`col` (1-based, columns in code points) with a
  message containing `message`.

The server regenerates `kir`/`payload.regex` with
`KET_UPDATE_VECTORS=1 mix test test/ket/flags/vectors_test.exs` (one case per line; biome skips these files).

## flags.json

```json
{
  "version": 1,
  "now": 1800000000000,
  "payloads": {"sdk": {"v": 1, "flags": [...], "sets": {}, "regex": {}, "segments": {}}, "server": {...}},
  "contexts": {"pro": {"user": {"appId": "user-42", "props": {"plan": "pro"}}}},
  "serverContexts": {},
  "cases": [
    {"name": "typed enum", "payload": "sdk", "flag": "size", "context": "pro", "type": "enum", "default": "small",
     "expect": {"value": "large", "variant": "l", "reason": "TARGETING_MATCH", "ruleId": "r1"}}
  ],
  "serverCases": []
}
```

Run each entry of `cases`: load `payloads[payload]` once, evaluate flag `flag` against `contexts[context]` with
`now()` = the top-level `now`, the caller default `default` (absent = none) and the typed accessor `type` (absent =
untyped; `boolean`, `string`, `number`, `integer`, `enum`, `json`). Compare `value`, `variant`, `reason`,
`reasonDetail`, `ruleId`, `errorCode`, `experimentId` and `policyModel` (absent = null/undefined), plus any other field `expect`
lists (`flagVersion`, `flagId`, `unit`, `track`). Values compare strictly: an integer flag returns an integer.
`serverCases` use `payloads.server` (Ket's own form: complete `server`-locality flags with `overrides`, `srv` rules,
`bucketBy: "usr"`, `policy` rules) and `serverContexts`; SDKs skip them.

The payload is what `/f/v1/rules` serves (05 §4.3, built by `Ket.Flags.Payload.build/2`). A flag object:
`key`, `id`, `fv` (state version), `type`, `enum` (enum flags: the member list), `salt`, `enabled`, `variants`
(`[[key, value], …]`), `off` (variant key), `prereq` (`[[flag, [allowed variants]], …]`), `targets`
(`[[variant, ["set", id]], …]`, ids into `sets`), `rules` (`{id, if: KIR, serve}` or `{id, if, rollout, split,
salt?}`), `default` (`{serve}` or `{rollout, split}`), `bucketBy`, `track`, `locality`, `exp` (`{id, rule}` or null),
`archived` (true while an archived flag is still served), `clientVisible` (whether a pk caller may see it; on every
flag, stubs included, so a server SDK builds a browser bootstrap locally with only these flags, 05 §6.5). A stub is
`{key, type, fv, locality: "server", enum?, clientVisible}`. Evaluation ignores `clientVisible`; payloads without it
(older servers) are valid.

Evaluation (05 §4.4), first match wins:

1. Flag missing → caller default, `ERROR`, errorCode `FLAG_NOT_FOUND`.
2. Stub (no `variants`) → caller default, `ERROR`, `NEEDS_REMOTE` (the SDK asks Ket).
3. `enabled` false → `off`, `DISABLED`.
4. Each prerequisite is evaluated (once per evaluation, memoized); its variant must be in the allowed list, else
   `off`, `DEFAULT`/`PREREQUISITE_FAILED`. A missing prerequisite flag fails; nesting deeper than 5 (a cycle) fails.
5. Server form only: `overrides` and `user.kv["$flags.<key>"]` = `{"variant", "expiresAt"?}` naming a variant and
   not expired (`expiresAt` > now) → that variant, `TARGETING_MATCH`/`OVERRIDE`.
6. Unit ∈ a target set (in `targets` order) → `TARGETING_MATCH`/`TARGET`.
7. Rules in order. The condition must evaluate to `true` (an error, a non-bool or a KIR that fails to load/validate
   skips the rule, OD-47; the unit is passed to KIR `bucket`/`layer`). `serve` → `TARGETING_MATCH`, ruleId. Else
   the unit is needed: missing → skip (remembered as `MISSING_UNIT`); `bucket(salt ?? flag.salt, "r", unit) >=
   rollout` → skip; else the variant whose cumulative range holds `bucket(flag.salt, "v", unit)` → `SPLIT`, ruleId.
7p. Server form only, a `policy` rule (05 §8.6.4) `{id, if, policy: {id, key, fallback, salt, status, holdoutBp,
   exploreBp, variants, exclude, model, modelAt, maxAgeMs}}`, after its condition matched: no unit → skip (as
   above); status not `learning`/`active`, no `variants`, or `exclude` (KIR) not evaluating to `false` → `fallback`,
   `TARGETING_MATCH`/`POLICY_OFF`; `b = bucket(salt, "x", unit)`: `b < holdoutBp × 10` → `fallback`,
   `TARGETING_MATCH`/`POLICY_HOLDOUT`; `b < (holdoutBp + exploreBp) × 10` → `variants[floor(bucket(salt, "v:" + flag key,
   unit) × len / 100000)]`, `SPLIT`, ruleId `<rule>#explore`; else `user.kv["$policy." + key]` = `{m, a}` (`m` an integer)
   while status is `active` and `now − modelAt ≤ maxAgeMs`, with `a[flag key]` a variant of the flag → that variant,
   `TARGETING_MATCH`/`POLICY`, `policyModel` = `m`; otherwise `fallback`, `TARGETING_MATCH`/`POLICY_LEARNING`. Every
   other 7p result has `policyModel` = `model`. SDKs never see these rules (the flag is a `server` stub).
8. `default`: `serve` → `DEFAULT` (reasonDetail `MISSING_UNIT` if a matching rule skipped for a missing unit);
   split without unit → `off`, `DEFAULT`/`MISSING_UNIT`; not in rollout → `off`, `DEFAULT`; else `SPLIT`, ruleId
   `$default`.
9. An `archived` flag's result has reason `STATIC` (the rest unchanged).

Units (`bucketBy`): `user` = `user.appId`, else `user.anonymousId`; `anonymous` = `user.anonymousId`; `usr` =
`user.id` (server); `attr:<dot.path>` = that context path. A unit is a non-empty string or a safe integer written in
base 10; anything else is missing. `experimentId` = `exp.id` when the result's ruleId is `exp.rule`.

Rollout cases (05 §4.1, §5.1; names `rollout <flag> <context>`): the `ro-*` flags share one salt, so
`ro-step-0` … `ro-step-100000` are one flag at the steps of a rollout plan and `ro-ab-25000` / `ro-ab-75000` one
split at two steps. Across them a unit only ever joins (inclusion is monotonic in the rollout) and keeps its variant
(the variant hash `v` ignores the rollout); a rule `salt` changes inclusion only, never the variant choice; a unit
out of a rule's rollout falls through to the next rule; a disabled flag (kill switch) serves `off` whatever the
rollout. Contexts `ro-*` cover 16 string units, an integer `appId`, non-ASCII units, `anonymous` and
`attr:group.company.id` units and a missing unit; `hash.json` holds the `r`/`v` buckets of those units. The
expectations come from an independent Python MurmurHash3 + evaluator, not from an SDK.

Typed accessors (R-14), applied after a non-error result: `boolean`/`string`/`number` check the JS type, `integer`
needs a safe integer (`3.0` is `3`), `enum` needs the flag's `enum` list to hold both the value and the caller
default; `json` accepts anything. A mismatch gives the caller default, `ERROR`, `TYPE_MISMATCH`.

## KIR (05 §3.6)

A node is a JSON scalar (`null`, bool, number, string: a literal) or an array `[opcode, ...args]`. Anything else, an
unknown opcode or a wrong arity is an error, raised at load (the server validates the whole tree) or at the latest
when the node is evaluated (`flags-core`); the vectors only hold malformed nodes that are always evaluated.

| Node | Meaning |
|---|---|
| `["v", path]` | variable; `path` is a dot path `"user.props.plan"` or, when a key holds `.` or is empty, an array `["user","props","a.b"]`. Missing → `null`. Walking into a non-object (string, list, null) → `null`. Only own keys count (JS: no prototype keys). A first segment bound by `exists`/`all` resolves to the element. |
| `["has", path]` | the value at `path` is not `null`/missing |
| `["list", a, …]` | list literal |
| `["==", a, b]` `["!=", a, b]` | total deep equality: never an error; different types are unequal; numbers compare by value (`1 == 1.0`); lists element-wise; objects by key set and values |
| `["<", a, b]` `<=` `>` `>=` | number×number or string×string (by Unicode code point, not UTF-16 unit), else error |
| `["v<", a, b]` `v<=` `v>` `v>=` `v==` | SemVer 2.0 precedence of two strings; an invalid version is an error |
| `["in", a, l]` | `l` evaluates to a list: deep-equality membership; else error. `["in", a, ["set", id]]`: membership in payload `sets[id]` (`set` is valid only there) |
| `["and", …]` `["or", …]` | ≥ 1 operand, left to right, short-circuit; every evaluated operand must be a bool |
| `["not", a]`, `["?:", c, a, b]` | `a`/`c` must be bool; only the chosen branch is evaluated |
| `["+", a, b]` `-` `*` `/` `%`, `["neg", a]` | numbers are IEEE-754 doubles; `+` also joins two strings; `/` or `%` by zero, `%` on non-integers, and a non-finite result are errors; `%` truncates (sign of the dividend) |
| `["fn", name, …args]` | `size(s\|l)` (code points / length), `startsWith(s,p)`, `endsWith(s,p)`, `contains(s,p)`, `lower(s)`, `upper(s)`, `now()` |
| `["re", s, id]` | `s` (string) has a match of payload `regex[id]` anywhere (search, not full match) |
| `["exists", l, "x", body]` `["all", l, "x", body]` | `l` must be a list of ≤ 100 elements; `body` (bool) is evaluated with `x` bound to each element, left to right, stopping at the first deciding element |
| `["bucket", salt]` | `bucket(salt, "b", unit)`; no unit → error |
| `["layer", salt, start, end]` | `start ≤ bucket(salt, "l", unit) < end`; no unit → error |
| `["seg", id]` | evaluate payload `segments[id]` (an inlined property cohort) |
| `["srv", kind, …]` | server-only lookup; an SDK treats it as an error (such flags have `server` locality and are never sent to SDKs) |

Cost caps every implementation enforces: KIR depth 600; 5000 nodes after `seg` references expand (load error); an evaluation budget of 10000 node visits and `matches()` subjects of at most 1024 code points (runtime errors, so the rule does not match); integer literals past the double range are a load error. The server compiler additionally limits regexes (no alternation or repeat inside a repeated group, at most 3 unbounded quantifiers).

Errors abort the whole condition (no CEL-style error absorption): the rule does not match (OD-47).

Normative details that every implementation must copy:

- **Numbers**: one type. Implementations with integers must round values past 2^53 like a double, and compute `+ - *`
  so the result equals the IEEE double result.
- **lower/upper**: per code point, Unicode default case mapping, no locale; a mapping that expands to several code
  points (`ß` → `SS`, `İ` → `i̇`) leaves the code point unchanged. No final-sigma context rule.
- **Regex**: payload regexes are already canonical (the server validates the portable subset and rewrites `\d \w
  \s .` to explicit ASCII classes and `[^\n]`, and always escapes metacharacters). Compile them with no flags as
  ECMAScript with `u`, RE2 as is, PCRE with UTF-8 and `dollar_endonly`. `java.util.regex` and Python `re` also
  match `$` before a final `\n`: there, translate the anchor `$` (in the canonical form: every `$` that is neither
  escaped nor inside `[...]`) to `\z` (Java) or `\Z` (Python).
- **SemVer**: strict 2.0 (no `v` prefix, exactly three numeric parts, no leading zeros in numeric identifiers); build
  metadata is ignored; numeric identifiers of any size compare by (length, digits).

## Context shape

The evaluation context is the JSON object whose paths KIR reads: `user.appId`, `user.anonymousId`, `user.props.*`,
`group.<type>.id`, `group.<type>.props.*`, `device.*`, `app.version`, `app.build`, `client`, `env`, `ctx.*` (§3.5).
The server additionally fills `user.id`, `user.kv`, `user.counts`, `user.profile`, `user.cohorts` (list of cohort
keys), `user.firstSeen`, `user.lastSeen`, `geo` and `request` for `srv` nodes.
