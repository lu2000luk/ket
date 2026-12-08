# React emails

An email body can be written in React Email: `templates/<key>/email.tsx` default-exports a component built from
`react-email` 6.11.14 components (including its `Tailwind` component). It is a fourth template format beside MJML,
HTML and text, with the same front matter, variables, validation (CAN-SPAM checks for marketing), preview and test
send. The server bundles it and renders it with `@react-email/render` 2.3.1 on the sandbox pool; it never runs in
the browser or the dashboard.

```tsx
---
subject: Hi {{ user.props.firstName | default: "there" }}
preheader: Your week in review
render: static
---
import { Body, Button, Heading, Html, Text } from "react-email";
import { Each, If, V, v } from "@ket/ui-kit/email";

export default function Welcome(props: any) {
  return (
    <Html>
      <Body>
        <Heading>Welcome, <V path="user.props.firstName" fallback="there" /></Heading>
        <If when="user.props.plan == 'pro'" else={<Text>Upgrade any time.</Text>}>
          <Text>Thanks for being Pro.</Text>
        </If>
        <Each of="vars.items" as="item">
          {(item: any) => <Text>{`Item ${item.name}`}</Text>}
        </Each>
        <Text>{`Team: ${props.vars.team}`}</Text>
        <Button href={v("ket.preferences_url")}>Email preferences</Button>
      </Body>
    </Html>
  );
}
```

Imports allowed in an email: `react`, `react-email`, `@react-email/render` and `@ket/ui-kit` (`/email`). Front
matter `subject` and `preheader` fill the parts the template content lacks; line numbers in errors stay those of
the file.

## Helpers (`@ket/ui-kit/email`)

| Helper | Liquid it stands for |
|---|---|
| `<V path="user.props.firstName" fallback="there" />` | `{{ user.props.firstName \| default: "there" }}` |
| `<If when="user.props.plan == 'pro'" else={…}>…</If>` | `{% if %}…{% else %}…{% endif %}` |
| `<Each of="vars.items" as="item">{(item) => …}</Each>` | `{% for item in vars.items %}…{% endfor %}` |
| `v("ket.preferences_url")` | `{{ ket.preferences_url }}` as a string (for `href`) |

The variables are those of every template (`user`, `vars`, `ket`, …). In `static` mode the props are one
variables proxy per namespace root, so `${props.user.props.firstName}` prints the Liquid output too.

## Render modes

Set with front matter `render:`.

- **`static`** (default): rendered **once** per template version into HTML and plain text whose variable parts are
  Liquid. Sends are ordinary Liquid renders, with no sandbox call, so broadcast throughput is the same as for MJML.
  Use it unless you need logic Liquid cannot express.
- **`per_message`**: the component runs per recipient with the real variables as props, within 200 ms per render.
  Recipient text is inserted as data and never parsed as Liquid. A render failure fails that delivery only, as a
  `template_invalid` error. Broadcasts that use a `per_message` template run at
  `min(engine rate, sandbox capacity)`, and the broadcast shows that rate in its estimate.

Both modes validate at compile time (variables, CAN-SPAM); compile errors carry `line N, column M` and the
compiler's code. templates.validate returns `compiled`: per locale, the parts as they will be sent.

## Editing

The template editor has a TSX body mode with a Compile button, diagnostics, the per-locale preview (desktop,
mobile, plain text), an HTML output tab and the render mode badge. Repo templates are plain files: commit
`templates/<key>/email.tsx` and the env's deploy pins it like every repo template.
