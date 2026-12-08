# UI Kit bindings

A binding says which item serves a **slot** in an env. Without a binding the slot shows Ket's built-in UI. The
version is always the one the env's deployed commit holds, so a deploy changes what a bound slot shows.

## Slots

| Slot | Item kind | |
|---|---|---|
| `consent_banner` | `consent_banner` | the consent banner |
| `feedback_widget` | `feedback_widget` | the feedback widget |
| `crash_dialog` | `crash_dialog` | the crash report dialog |
| `survey` | `survey` | the env's default survey template |
| `survey:<srv_… or survey key>` | `survey` | one survey's template (stored with the `srv_` id) |
| `survey_kit` | `survey_kit` | the env's default input kit |
| `survey_kit:<srv_… or survey key>` | `survey_kit` | one survey's kit |
| `in_app` | `in_app` | the env's default in-app message layout |
| `in_app:<message key>` | `in_app` | one message's layout (key `[A-Za-z0-9][A-Za-z0-9_.-]{0,127}`) |

Lookup order: `survey:<id>` (or `in_app:<key>`) first, then the base slot. A served survey also uses its own
`ui.template`/`ui.kit` (surveys.update) before the env default.

## Ops

```json
// ui_kit.bind: PUT /api/v1/environments/<env_id>/ui-kit/bindings
{ "slot": "survey:srv_…", "item": "ui/survey/calm-nps",
  "variants": { "flag": "survey-look", "map": { "control": null, "calm": "calm" } } }
```

| Field | |
|---|---|
| `slot` | a slot above; the item's kind must match the slot's |
| `item` | a `uik_` id or the item's repo path |
| `variants` | optional: exactly one of `experiment` (`exp_…`) or `flag` (a flag key), and `map` |
| `variants.map` | ≤ 50 entries, flag variant → item variant key, or `null` for the base item; keys must be the flag's variants, values the variants the env's deployed version holds |

- ui_kit.bind and ui_kit.unbind need `ui:deploy`, are audited, and need approval in envs whose protection lists
  `ui:deploy` (environments.protection_update). In production envs both ask for confirmation.
- ui_kit.unbind (`DELETE …/ui-kit/bindings/<slot>`) returns the slot to the built-in UI; 404 when it is not bound.
- ui_kit.bindings (`ui:read`) pages the env's bindings by slot.
- ui_kit.delete refuses an item bound in any env.

See [variants and locales](../../guides/ui-kit/variants-and-locales.md) for how variants resolve per user.

## Descriptors

The SDK gets one descriptor per bound slot from `POST /f/v1/evaluate` with `include: ["ui"]` or
`GET /f/v1/bootstrap?include=ui` (with `anonymous_id`, `app_id`, `locale`, `ui_preview`, `ui_platform`):

```json
{ "ui": { "consent_banner": { "id": "uik_…", "v": "uiv_…", "kind": "consent_banner", "rt": "preact@11.2.0",
          "js": "9f2c….js", "css": "41aa….css", "pre": [["…js", "sha384-…"]], "str": ["….json", "sha384-…"],
          "sri": { "js": "sha384-…", "css": "sha384-…" }, "sandbox": "shadow", "prefetch": "eager",
          "props": "static", "motion": { "enter": "spring-subtle" }, "locale": "en", "dir": "ltr" } },
  "ui_look": { … } }
```

A descriptor is a few hundred bytes; nothing else is sent until a UI is needed. Served surveys carry
`ui: {template, kit}` descriptors in the survey itself, so eligibility stays one round trip.
