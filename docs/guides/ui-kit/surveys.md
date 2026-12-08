# Survey templates and input kits

A custom survey has two parts: a **template** (`ui/survey/<name>/`), the frame (placement, header, progress, the
question area, navigation, thank-you and error states, motion between steps), and an **input kit**
(`ui/survey_kit/<kit>/`), the input of each question type. Each is optional: a template without a kit uses the
built-in inputs; a kit without a template restyles the inputs inside Ket's renderer.

## Template

```tsx
// ui/survey/calm-nps/index.tsx
import { KitInput, type SurveyUiProps } from "@ket/ui-kit";

export default function Survey({ survey, step, error, strings, actions }: SurveyUiProps & { error?: string }) {
  const q = survey.questions[step];
  return (
    <section role="dialog" aria-labelledby="q" class="card">
      <h2 id="q">{q.prompt}</h2>
      <KitInput question={q} />
      {error === "required" && <p class="text-ket-error">{strings.required}</p>}
      <nav>
        {step > 0 && <button onClick={actions.back}>{strings.back}</button>}
        <button onClick={actions.next}>{strings.next}</button>
        <button onClick={actions.dismiss} aria-label={strings.close}>×</button>
      </nav>
    </section>
  );
}
```

- Props: `survey` (the served survey), `step`, `answers`, `kit`, `error` (`"required"` while a required question
  is unanswered). Actions: `answer(id, value)`, `next()` (submits after the last question on the logic path),
  `back()`, `submit()`, `dismiss()`.
- `<KitInput question={q} />` renders the kit's input for the question, with `value`, `onChange` (`answer`) and
  `onCommit` (`next`) wired to the survey on screen. HTML templates use `data-ket-kit="<question id>"` or
  `data-ket-kit="current"`.
- `ui.json` `kit` names the template's default kit: `"kit": "ui/survey_kit/rounded"` (it must exist in the same
  commit).
- A template that never calls `submit`/`next` compiles with a `survey_submit_missing` warning.

## Kit

```json
// ui/survey_kit/rounded/kit.json
{
  "inputs": { "nps": "inputs/scale.tsx", "csat": "inputs/scale.tsx", "rating": "inputs/scale.tsx",
              "single_choice": "inputs/choice.tsx" },
  "custom": {
    "color-pick": {
      "component": "inputs/color-pick.tsx",
      "label": "Color pick",
      "settings_schema": { "type": "object", "properties": { "palette": { "type": "array", "items": { "type": "string" } } } },
      "value_schema": { "type": "string", "pattern": "^#[0-9a-f]{6}$" }
    }
  }
}
```

`inputs` maps the built-in question types (`nps`, `csat`, `ces`, `rating`, `single_choice`, `multi_choice`,
`open_text`) to input files. Types the kit omits, a custom type it lacks, or an input that fails to load render
with the built-in input, so a kit can restyle three inputs and keep the rest. Each input is its own lazy chunk:
only the inputs a survey uses download. Reference: [`kit.json`](../../reference/ui-kit/kit-json.md).

Every input implements `KitInputProps`:

```tsx
// ui/survey_kit/rounded/inputs/scale.tsx
import type { KitInputProps } from "@ket/ui-kit";

export default function Scale({ question, value, onChange, onCommit, ids, error }: KitInputProps<number>) {
  const lo = question.type === "nps" ? 0 : 1;
  const hi = question.type === "nps" ? 10 : question.type === "csat" ? 5 : question.type === "ces" ? 7 : question.scale ?? 5;
  return (
    <div role="radiogroup" aria-labelledby={ids.label} aria-invalid={!!error} aria-describedby={ids.error}>
      {Array.from({ length: hi - lo + 1 }, (_, i) => lo + i).map((n) => (
        <button role="radio" aria-checked={value === n} onClick={() => { onChange(n); onCommit(); }}>{n}</button>
      ))}
    </div>
  );
}
```

An input owns its accessibility: label association (`ids.label`, `ids.description`, `ids.error`), keyboard use and
`aria-invalid`. Choice questions with Other get `other: {value, onChange}` (answered under `<id>.other`).

A kit renders with its own runtime (Preact or React) under a template of either. The default kit is the
`survey_kit` scaffold of ui_kit.create (`inputs/scale.tsx`, `inputs/choice.tsx`, `inputs/text.tsx`): fork it.

## Custom question types

`custom` entries add question types `custom:<name>` (`[a-z0-9][a-z0-9_-]{0,63}`):

- `settings_schema`: the question's settings. The survey editor's Add question lists the kit's custom types and
  generates a settings form from it (strings, enums, numbers, booleans, string lists; JSON otherwise). Settings are
  at most 8 KB.
- `value_schema`: the answer. surveys.create and surveys.update copy it into the question (from the survey's kit,
  else any kit of the project defining the type); answers are validated on submit (`400 invalid_input`, reason
  `answer_invalid`).
- Both schemas are the flag-schema subset (`type`, `enum`, `pattern`, `minimum`, `maximum`, `items`,
  `properties`, `required`, …); a schema outside it refuses the push.
- Results count answers by value while there are at most 50 distinct values; logic rules take `answered` and
  `skipped`.
- Without its kit the built-in renderer shows a custom question as a text field read as JSON.

## Choosing the template and kit

- Per survey: surveys.update `ui: {template, kit}` (a `uik_` id or a repo path; `null` clears). The survey editor's
  Look panel has Template and Input kit pickers and previews with them.
- Per env: bind the slots `survey` and `survey_kit` (defaults), or `survey:<srv_…>` and `survey_kit:<srv_…>` for
  one survey. A served survey uses the `survey:<id>` binding, else the survey's own item (the version its env
  runs), else the env default; the kit likewise.

The SDK shows a survey with a template through the UI loader; the answers are sent exactly as the built-in
renderer sends them. A template that fails shows `@ket/ui/survey`.
