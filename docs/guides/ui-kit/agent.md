# Building UIs with the agent

The Ket agent can write, check and fix a UI Kit item for you. In the [UI Kit page](dashboard.md) it works on the
item you have open as a **`ui_kit` workspace**: it reads the editor's files (unsaved edits included), changes them,
compiles, looks at the result in the live preview and checks it before it proposes anything. Nothing is committed
until you accept the change into the editor and press Save.

## Starting

- **Create with agent** (Items tab): describe the UI and, optionally, add a screenshot of your site (PNG, JPEG or
  WebP up to 2 MB). Ket creates the item (blank, or from the starter you pick) and opens its editor with the agent
  side already working on the prompt. The screenshot goes to the model as an image and becomes the preview's host
  page, so placement and contrast are judged against your site. A URL of your site is not fetched.
- **Agent** in the editor's right column: ask for any change. The shortcuts "Fix the problems", "Check
  accessibility" and "Change the design…" seed common requests.
- **Fix with agent** in the problems list sends the failing checks and diagnostics to the agent.

## What the workspace holds

The editor sends the agent `{kind: "ui_kit", project_id, item, path, ui_kind, branch, entry, files, preview,
problems, site_image}`:

- `files`: the editor's buffer, paths relative to the item, entry first;
- `ui_kind`: the kind, so the agent follows its [contract](README.md#kinds-and-their-contracts);
- `preview`: true while an editor is open that can answer the preview tools below;
- `problems`: the checks and diagnostics failing in the editor;
- `site_image`: the site screenshot, if you added one.

## What the agent does

1. Writes the files, starting from a starter (`ui_kit.starters`) when that helps.
2. Compiles the buffer with its files over it (`ui_kit.compile`) and fixes every error diagnostic.
3. Takes screenshots with `ui_preview_snapshot` (device phone, tablet, desktop or Android webview, light or dark, a
   fixture state), usually light and dark at phone and desktop width.
4. Runs `ui_a11y_check` (light or dark): Ket's checks (contrast of text over its real background, target size,
   accessible names, alt text, dialog labels, the modal focus trap, reduced motion), axe-core's rules and the compile
   diagnostics.
5. Fixes what fails, for at most 3 rounds, then proposes the result and says what still fails.

`ui_preview_snapshot` and `ui_a11y_check` run in your browser, not on the server: each call shows as a card that
the open editor answers by compiling the draft, rendering it in an off-screen preview frame and returning the
screenshot or the failures. They exist only for a run that started with a `ui_kit` workspace and while the editor
is open.

## The proposal

The agent ends with `workspace_propose`: the changed and new files (complete contents), the files to delete, a
one-line summary, the check result and the screenshots that show it. The card shows the summary, the check line,
the screenshots and **Show changes** (the diff against your buffer). **Accept** puts the files into the editor as
unsaved changes (Undo is in the toast); **Reject** drops them. Save commits them to the item's branch as usual.

## Over MCP

An MCP client has the same agent Ops: `ui_kit.files`, `ui_kit.starters` and `ui_kit.compile` (diagnostics, sizes
and the kind-contract checks), plus `ui_kit.update_files` to commit. The preview tools do not exist there, since
there is no dashboard frame to render in.
