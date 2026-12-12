# KEX expressions

KEX is the small expression language of flag rules, AI routing rules, request trace keep expressions and the AI
proxy's client-abort policy. Its syntax is a strict subset of [CEL](https://cel.dev): if you have written a CEL or
JavaScript condition, you can write KEX.

```text
user.props.plan == "pro" && semver(app.version) >= semver("2.3.0")
geo.country in ["IT", "DE"] && !inCohort("churned")
has(user.props.company) && user.props.company.endsWith(".edu")
bucket("spring-promo") < 5000
```

Ket compiles every expression when you save it. A mistake fails the save with its line, column and a hint, so a
broken rule never reaches an SDK. Check one without saving with
[`flags.validate_expression`](api/flags/flags.validate_expression.md):

```tryit op=flags.validate_expression
{"project_id": "prj_01h455vb4pex5vsknk084sn02q",
 "expression": "user.props.plan == \"pro\" && semver(app.version) >= semver(\"2.3.0\")"}
```

## Where KEX is used

| Feature | Field | Variables |
|---|---|---|
| Feature flags | a rule's `expr` ([`flags.update`](api/flags/flags.update.md)) | [the evaluation context](#variables-of-flag-rules) |
| AI routing rules | `when` ([`ai_routing_rules.create`](api/ai/ai_routing_rules.create.md)) | `request.*`, `user.*`, `client`, `key.*`, `conversation.*`, `spending.*`, `flag("key")` |
| Request traces | the keep expression ([`request_trace_settings.update`](api/insights/request_trace_settings.update.md)) | `request.*`, `response.*`, `auth.*`, `scripts.*`, `ai.*`, `geo.*` ([list](../guides/request-analysis.md#expressions)) |
| AI client aborts | `on_client_abort_when` ([`ai_aliases.set_targets`](api/ai/ai_aliases.set_targets.md)) | the request's routing variables |

The language is the same everywhere; only the variables differ. An unknown variable is a compile error whose hint
lists the variables that exist.

## Syntax

| Kind | Forms |
|---|---|
| Literals | `true`, `false`, `null`, numbers (`42`, `0.5`, `1e3`), strings in `"…"` or `'…'` (escapes `\\ \" \' \n \t \uXXXX`), lists `[1, 2, 3]` |
| Logic | `&&`, `\|\|`, `!`, `cond ? a : b` |
| Comparison | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in` |
| Arithmetic | `+`, `-`, `*`, `/`, `%` (`%` on integers only; `+` also joins two strings) |
| Access | `a.b`, `a["key with spaces"]`, calls `f(x)` and methods `x.f(y)` |

Precedence, lowest first: `?:`, `||`, `&&`, comparisons, `+ -`, `* / %`, unary `! -`, then member access and calls.
`&&` and `||` stop at the first operand that decides the result. Comparisons do not chain: `a < b < c` is a
syntax error.

Not in KEX: map literals, bytes, unsigned integers, `?.`, `type()`, and CEL macros other than `exists` and `all`.

## Types

| Type | Values | Notes |
|---|---|---|
| bool | `true`, `false` | No truthiness: `&&`, `\|\|`, `!` and `?:` need a bool. `user.props.beta` alone is a bool only if the property holds one. |
| number | one numeric type, like JavaScript | Integers are exact up to 2^53. Dividing by zero is an error. |
| string | UTF-8 | Compared by code point, not by locale. |
| list | context lists and list literals | `in`, `exists`, `all`, `size()` |
| version | `semver("1.2.3")` | SemVer 2.0 order. Compare versions only with versions. |
| null | missing attributes | A missing property reads as `null`. |

Times are numbers of epoch milliseconds: `now()` is the evaluation time, `days(n)`, `hours(n)` and `minutes(n)`
are durations in milliseconds, and `time("2026-12-01T00:00:00Z")` is turned into a number when the expression
compiles.

```text
user.firstSeen > now() - days(7)          // users first seen in the last 7 days
now() < time("2027-01-01T00:00:00Z")      // until New Year, UTC
```

Ket knows the type of every built-in variable and of every property whose type is declared. A comparison that can
never be true, such as `user.props.age == "x"` for a declared number, fails at compile time. Undeclared
properties are checked when the rule runs.

## Errors at run time

A run-time error never throws to your app. It makes the current condition false, and the evaluation moves on to
the next rule:

- `null < 5`, `"a" + 1`, `semver("not a version")` and `%` on a fraction are errors: the rule does not match.
- `==` and `!=` never fail. Values of different types are simply not equal, so `user.props.plan != "free"` is
  `true` for a user without a `plan`. Test presence with `has(user.props.plan)`.
- [`flags.explain`](api/flags/flags.explain.md) shows a rule that failed this way with the step `error`.

## Functions

| Function | Returns | Example |
|---|---|---|
| `has(path)` | whether the attribute is set | `has(user.props.company)` |
| `size(x)`, `x.size()` | length of a string (in code points) or a list | `size(user.props.tags) > 0` |
| `s.startsWith(p)`, `s.endsWith(p)`, `s.contains(p)` | bool | `user.props.email.endsWith("@acme.com")` |
| `s.lower()`, `s.upper()` | string | `device.os.lower() == "ios"` |
| `s.matches(re)` | bool; `re` is a string literal | `user.appId.matches("^test-")` |
| `semver(s)` | a version | `semver(app.version) >= semver("2.3.0")` |
| `now()`, `days(n)`, `hours(n)`, `minutes(n)`, `time(lit)` | numbers (epoch ms, ms) | `user.lastSeen < now() - days(30)` |
| `list.exists(x, cond)`, `list.all(x, cond)` | bool; `x` is bound in `cond` | `user.props.roles.exists(r, r == "admin")` |
| `ip.inCidr(lit)` | bool; evaluated by Ket, so the flag is too | `request.ip.inCidr("10.0.0.0/8")` |
| `inCohort("key")` | bool | `inCohort("power-users")` |
| `bucket("salt")` | the unit's hash bucket, 0 to 99 999 | `bucket("promo-x") < 5000` is a stable 5 % |
| `inLayer("key", start, end)` | bool | written by experiments; rarely by hand |

Regular expressions in `matches` use a portable subset that behaves the same in every SDK: literals, `.`,
classes `[...]`, `\d \w \s`, anchors `^ $`, groups `( )` and `(?: )`, alternation `|` and greedy quantifiers
`* + ? {m,n}`. Back-references, look-around, named groups, flags and Unicode classes are refused at compile time.

## Variables of flag rules

| Root | Fields | Read where |
|---|---|---|
| `user` | `appId`, `anonymousId`, `props.<key>` | in the SDK, from the context you pass |
| `user` | `id` (`usr_…`), `kv.<key>`, `counts["<event>"]`, `firstSeen`, `lastSeen`, `profile.<key>`, `flags`, `offers` | by Ket only |
| `group` | `<type>.id`, `<type>.props.<key>` | in the SDK |
| `device` | `id`, `os`, `osVersion`, `type`, `model`, `locale`, `timezone` | in the SDK |
| `app` | `version`, `build` | in the SDK |
| `client` | the client slug, such as `"web"` or `"ios"` | in the SDK |
| `geo` | `country`, `region`, `city`, `continent` | by Ket only (from the request IP) |
| `request` | `ip`, `userAgent` | by Ket only |
| `ctx` | `<key>`: your own attributes | in the SDK |
| `env` | the environment kind, such as `"production"` | in the SDK |

A flag whose rules read only "in the SDK" variables is evaluated inside a server SDK with no request per read. One
variable that only Ket has (and target lists over 50 000 ids, per-user overrides, prerequisites on such flags or a
`flags.evaluate` hook) makes the whole flag *evaluated by Ket*: server SDKs then ask Ket for it. The flag page shows
which of the two applies and why.

`inCohort` of a cohort defined only by user properties is inlined into the rule and stays local. Behavioral
cohorts ("did `purchase` 3 times in 30 days") are looked up by Ket.

## Limits

| Limit | Value |
|---|---|
| Source | 4 KB |
| Syntax tree | 500 nodes |
| Nesting | 32 levels |
| List literal | 1 000 items (upload bigger lists as [target lists](api/flags/flags.upload_targets.md)) |

## Examples

```text
// beta testers and staff
user.props.beta == true || user.props.email.endsWith("@example.com")

// a new feature on recent app builds, outside two countries
semver(app.version) >= semver("4.0.0") && !(geo.country in ["CN", "RU"])

// a stable 10 % of users with more than 5 purchases
user.counts["purchase"] > 5 && bucket("loyalty-test") < 10000

// AI routing: long prompts go to a bigger model
request.est_input_tokens > 50000

// request traces: keep slow AI calls
request.type == "ai" && response.duration_ms > 3000
```
