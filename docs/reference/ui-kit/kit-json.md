# `kit.json`

The manifest of a survey input kit, `ui/survey_kit/<kit>/kit.json` (guide:
[survey templates and input kits](../../guides/ui-kit/surveys.md)). A kit may also have a `ui.json` (title,
runtime, budget).

```json
{
  "inputs": {
    "nps": "inputs/scale.tsx",
    "csat": "inputs/scale.tsx",
    "ces": "inputs/scale.tsx",
    "rating": "inputs/scale.tsx",
    "single_choice": "inputs/choice.tsx",
    "multi_choice": "inputs/choice.tsx",
    "open_text": "inputs/text.tsx"
  },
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

| Key | Type | |
|---|---|---|
| `inputs` | `{<question type>: <file>}` | built-in types: `nps`, `csat`, `ces`, `rating`, `single_choice`, `multi_choice`, `open_text`; each file must be in the kit and default-export the input |
| `custom` | `{<name>: {...}}` | custom question types `custom:<name>`, name `[a-z0-9][a-z0-9_-]{0,63}` |
| `custom.<name>.component` | file | required; the input |
| `custom.<name>.label` | string | shown in the survey editor's Add question |
| `custom.<name>.settings_schema` | JSON Schema | the question's settings (≤ 8 KB); the editor builds a form from it |
| `custom.<name>.value_schema` | JSON Schema | the answer, validated on submit (`400 invalid_input`, `answer_invalid`) |

Schemas are the flag-schema subset (`type`, `enum`, `const`, `properties`, `required`, `additionalProperties`,
`items`, `minItems`, `maxItems`, `minimum`, `maximum`, `minLength`, `maxLength`, `pattern`, `anyOf`, `allOf`,
`oneOf`, …); a schema outside it refuses the push.

Missing types, custom types the kit lacks and inputs that fail to load render with the built-in input. Every input
compiles into its own lazy chunk. Inputs receive `KitInputProps`
([`@ket/ui-kit`](ui-kit-api.md#kitinputprops)).
