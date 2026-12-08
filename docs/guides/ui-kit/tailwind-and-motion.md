# Tailwind and motion in UIs

## Tailwind

The server compiles Tailwind 4.3.5 per item with the standalone binary (`KET_TAILWIND_BIN`, sha256-checked in the
image); nothing runs in the browser and nothing is fetched from a CDN. Tailwind runs when the item has a
`styles.css` or uses `class`, `className` or `clsx(` in its own or its components' files. Without a `styles.css` the
compiler generates `@import "tailwindcss";`. Source detection covers the item's files only, and the output is
minified.

```css
/* ui/survey/calm-nps/styles.css */
@import "tailwindcss";

@utility card {
  @apply rounded-ket bg-ket-surface p-5 text-ket-fg shadow-none ring-1 ring-ket-border;
}
```

The env's look is available as theme variables, so a UI follows the env's theme (light, dark, accent, radius, font)
without hard-coded colours:

| Utility | Token |
|---|---|
| `bg-ket-surface`, `text-ket-fg`, `text-ket-muted` | surface, foreground, muted text |
| `bg-ket-accent`, `text-ket-accent-fg`, `ring-ket-accent` | accent and the text on it |
| `border-ket-border`, `border-ket-line` | borders, dividers |
| `text-ket-error` | errors |
| `bg-ket-backdrop` | modal backdrop |
| `rounded-ket`, `font-ket` | radius, font |

They read the `--ket-*` custom properties the kit runtime sets on the mount (`--ket-accent`, `--ket-surface`, …);
plain CSS can use those too. The look is the env's widget look (accent, background, contrast, in OKLCH with WCAG
minimums), in both schemes when it is `auto`.

With `"sandbox": "shadow"` the CSS is rewritten for shadow roots: `:root` becomes `:host`, and the `@property`
registrations (ignored in shadow roots) become initial values on `:host` and its descendants, so every `--tw-*`
variable has its default. The CSS is adopted as a constructed stylesheet, which works under a strict `style-src`.

## Motion presets

`ui.json` `motion` names presets for `enter` and `exit` (the kit runtime plays them on mount and close); `step`
and `list` are also accepted, for an item's own use:

```json
{ "motion": { "enter": "spring-subtle", "exit": "fade-fast" } }
```

| Preset | |
|---|---|
| `none` | no animation |
| `fade`, `fade-fast` | opacity, 160 / 110 ms |
| `slide` | 8 px up, 200 ms |
| `scale` | from 96 %, 180 ms |
| `spring-subtle`, `spring-bouncy` | an overshooting curve, 320 / 420 ms |
| `sheet` | from below the viewport, 280 ms |

The kit runtime runs them with the Web Animations API; exits play the enter preset reversed and faster (0.7×).
With `prefers-reduced-motion` (`env.reducedMotion`, also `data-reduced-motion` on the mount) nothing animates.
HTML snippets use `data-ket-motion="enter:<preset>"` on any element.

## The `motion` library

`motion` 14.14.0 is on the allow-list and part of the shared runtime chunk:

- `motion/mini` and `animate` from `motion` work on both runtimes.
- `motion/react` needs `"runtime": "react"`; under `preact` the push check refuses it with a diagnostic that
  offers the switch.

```tsx
import { animate } from "motion";
import { useEffect, useRef } from "react";
import type { SurveyUiProps } from "@ket/ui-kit";

export default function Survey({ step, env }: SurveyUiProps) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (ref.current && !env.reducedMotion) animate(ref.current, { opacity: [0, 1], y: [6, 0] }, { duration: 0.18 });
  }, [step]);
  return <div ref={ref}>…</div>;
}
```

Respect `env.reducedMotion` in your own animations; the presets do it for you.

Icons: `lucide-react` 1.77.0, tree-shaken (only the icons you import ship).
