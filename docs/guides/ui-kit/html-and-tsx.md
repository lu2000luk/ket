# Writing UIs in HTML and TSX

## Item layout

```text
ui/<kind>/<name>/ui.json            # manifest (reference: ui.json)
ui/<kind>/<name>/index.tsx          # TSX entry, or index.html (an HTML snippet)
ui/<kind>/<name>/styles.css         # optional Tailwind entry
ui/<kind>/<name>/strings/<locale>.json
ui/<kind>/<name>/assets/*           # images, fonts, JSON, SVG; content-hashed on compile
ui/<kind>/<name>/variants/<key>/*   # files that replace base files in variant <key>
ui/<kind>/<name>/fixtures/*.json    # preview props sets
ui/survey_kit/<kit>/kit.json        # question type → input file (reference: kit.json)
ui/component/<name>/…               # shared parts, imported as "@ui/<name>"
templates/<key>/email.tsx           # React email body
```

Kinds are `survey`, `survey_kit`, `consent_banner`, `feedback_widget`, `crash_dialog`, `in_app`, `component` and
`email`; an unknown directory under `ui/` refuses the push. Item names are slugs (`[a-z0-9][a-z0-9_-]{0,63}`).
Limits per item: 200 files, 2 MB of sources, 4 MB of assets. `ui.json` is required for the shown kinds and optional
for `component` and `survey_kit` (a kit needs `kit.json`). See [`ui.json`](../../reference/ui-kit/ui-json.md).

The entry is `ui.json` `entry`, else the first of `index.tsx`, `index.ts`, `index.jsx`, `index.js`, `index.html`.
A code entry needs a default export: the component.

## TSX

```tsx
// ui/consent_banner/soft/index.tsx
import type { ConsentUiProps } from "@ket/ui-kit";
import { useState } from "react";

export default function Banner({ purposes, strings, actions }: ConsentUiProps) {
  const [open, setOpen] = useState(false);
  return (
    <div class="fixed inset-x-4 bottom-4 rounded-ket bg-ket-surface p-4 text-ket-fg">
      <p>{strings.text}</p>
      {open &&
        purposes.filter((p) => !p.required).map((p) => <label key={p.key}><input type="checkbox" /> {p.label}</label>)}
      <button onClick={() => actions.denyAll()}>{strings.deny}</button>
      <button onClick={() => setOpen(true)}>{strings.settings}</button>
      <button class="bg-ket-accent text-ket-accent-fg" onClick={() => actions.grantAll()}>{strings.accept}</button>
    </div>
  );
}
```

- `import ... from "react"` works under the default `preact` runtime: `react` and `react-dom` resolve to
  `preact/compat` at compile time. Set `"runtime": "react"` for libraries that need real React (such as
  `motion/react`); see [budgets](budgets.md) for the cost.
- Props types per kind come from `@ket/ui-kit` ([reference](../../reference/ui-kit/ui-kit-api.md)). TSX is
  type-checked on the server; errors fail the compile unless the project setting `ui.require_typecheck` is off
  (then they are warnings).
- Imports: the [allow-list](vendoring.md) (`preact`, `react`, `react-dom`, `motion`, `lucide-react`, `clsx`,
  `@ket/ui-kit`, plus packages an admin vendored), `@ui/<name>` components present in the same commit, and relative
  files inside the item. Anything else is `ui_import_not_allowed`.
- Assets: `import logo from "./assets/logo.svg"` gives the hashed URL. Assets download only when the UI uses them.

### Components

`ui/component/<name>/` holds shared parts: buttons, a header, icons. Import them as `@ui/<name>` (or
`@ui/<name>/<file>`); they may export named parts only. A component counts toward the budget of each item that
imports it, and a change to it recompiles its importers.

## HTML snippets

An `index.html` entry stays HTML. The kit runtime clones it into the mount and binds it to the props:

```html
<!-- ui/in_app/promo/index.html -->
<div class="card" data-ket-motion="enter:spring-subtle">
  <img src="./assets/hero.png" alt="">
  <h2>{{ message.content.title }}</h2>
  <p data-ket-if="message.content.body">{{ message.content.body }}</p>
  <template data-ket-each="message.content.buttons" data-ket-as="b">
    <button data-ket-action="click" data-ket-arg="{{ index }}">{{ b.label }}</button>
  </template>
  <button data-ket-action="dismiss" aria-label="{{ strings.close }}">×</button>
</div>
<script type="module" src="./behaviour.ts"></script>
```

| Syntax | Effect |
|---|---|
| `{{ path }}` | text or attribute value from the props (`strings.title`, `survey.questions[0].prompt`); always escaped. In `href`, `src`, `action`, `formaction`, `xlink:href` and `poster` only `http(s):`, `mailto:`, `./`, `/` and `#` URLs are kept |
| `data-ket-action="<action>"` | calls the kind's action on click; on a `<form>`, on submit with the form fields as the argument; `data-ket-arg` passes a value |
| `<template data-ket-each="<path>">` | repeats the content per list item, as `item` (or `data-ket-as`) with `index` |
| `data-ket-if="<expr>"` | shows the element while the expression holds |
| `data-ket-input="<question id>"` | a native input bound to that answer |
| `data-ket-kit="<question id>"` | the survey kit's input for that question (`current`: the step's question) |
| `data-ket-motion="enter:<preset>"` | a motion preset on enter |

Expressions are paths, literals (`'x'`, `2`, `true`, `null`), `!`, `== != > < >= <=` (loose, like Liquid: `"2" == 2`),
`&&` and `||` (`&&` binds tighter). There is no `eval`.

Refused at push time: inline `<script>` without `src`, `on*=` attributes, `javascript:` URLs and `<base>`. Add
behaviour with `<script type="module" src="./behaviour.ts">`: its default export is called with the props plus
`root` (the mounted element) and may return a cleanup function.

```tsx
// ui/in_app/promo/behaviour.ts
export default function ({ root, ket }: { root: HTMLElement; ket: { track(n: string): void } }) {
  const io = new IntersectionObserver(() => ket.track("promo_seen"));
  io.observe(root);
  return () => io.disconnect();
}
```

## Fixtures

`fixtures/*.json` are props sets for previews (first question, thank-you, error state, long text). They are not
shipped to users.

## Sandbox

`"sandbox": "shadow"` (default) mounts the UI in an open shadow root of a `<ket-ui>` host with `all: initial`, its
CSS adopted as constructed stylesheets: your page's CSS does not leak in, the UI's does not leak out. `"iframe"`
mounts it in a sandboxed full-viewport iframe of Ket's `frame.html` (`allow-scripts allow-forms`, props and
actions over `postMessage`), for UIs that need full isolation or `position: fixed` under transformed ancestors.
Modal kinds (feedback widget, crash dialog) get a focus trap with Escape.
