# Variants and locales

## Variants (A/B)

An item can have up to 20 variants, keyed by slugs:

- **File variants**: `variants/<key>/…` holds files that replace base files (another `index.tsx`, other
  `styles.css`, other strings). Each variant is checked and compiled at push time with its own files.
- **Props-only variants**: `ui.json` `"variants": {"calm": {"props": {"headline": "Quick question"}}}` change only the
  props (sent as the UI's `data`).

A binding maps a multivariate flag's (or an experiment's) variants to item variants; `null` is the base:

```json
{ "env_id": "env_…", "slot": "survey", "item": "ui/survey/calm-nps",
  "variants": { "experiment": "exp_…", "map": { "control": null, "calm": "calm" } } }
```

Use exactly one of `experiment` or `flag` (a flag key). The map's keys must be the flag's variants (at most 50),
and the env's deployed version must hold the mapped item variants.

The server evaluates the flag per user while building the descriptors, whatever the flag's client visibility, and
records the exposure with `$eval_source` `ui`. `$ui_shown` and the other `$ui_*` events carry `$ui_variant`, so
"survey completed" or "consent granted" compare variants in the experiment's results. Call `ket.ui.refresh()` after
`identify` so the descriptors follow the identified user.

## Locales

`strings/<locale>.json` per item, a flat object of strings:

```json
{ "title": "Quick question", "next": "Continue", "close": "Close" }
```

```json
// ui.json
{ "locales": { "default": "en", "rtl": ["ar", "he"] } }
```

- The default locale's keys are the reference: a key another locale lacks falls back to the default one, and the
  push reports the missing keys per locale as warnings.
- Each locale's strings are compiled into their own content-addressed file, so a client downloads only its locale.
- The locale is the evaluation context's `locale`, then the user property `$locale`, then the request's
  `Accept-Language`; an exact tag wins, then the language, then the default.
- `env.dir` is `rtl` for the locales in `locales.rtl` and for `ar`, `he`, `fa` and `ur`; the kit runtime sets
  `dir` and `lang` on the mount.

Your UI reads `strings.<key>` (TSX) or `{{ strings.key }}` (HTML).
