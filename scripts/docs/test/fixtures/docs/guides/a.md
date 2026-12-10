# Guide A

## Setup `flags_list`

[ok file](b.md), [ok anchor](b.md#second-part), [ok self](#setup-flags_list), [ok repeat](b.md#second-part-1),
[web](https://example.com) and `[not a link](nowhere.md)`.

[missing file](nope.md) and [missing anchor](b.md#nope).

```
bare fence
```

```ts
const n: number = "script";
await events.trigger("x");
```

```ts
import { init } from "@ket/js";
init(42);
```

```tsx
import type { SurveyUiProps } from "@ket/ui-kit";
export default function S({ step }: SurveyUiProps) {
  return <div class="x">{step.toFixed()}{step.nope}</div>;
}
```

```ts nocheck skipped on purpose
this is not typescript
```
