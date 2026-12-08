# The UI Kit page

The dashboard's UI Kit area (`/:org/:project/:env/ui-kit`, permission resource `ui`) is where you create, edit,
preview, check, deploy and bind the custom UIs of this guide. It has three tabs and one editor per item. Every
action is an Op, so the same work runs from scripts, the app API and MCP (see the Ops list in the
[overview](README.md#ops)).

## Items

The gallery lists the project's items as live thumbnails: each card compiles its item (`ui_kit.compile` with
`inline`) when it scrolls into view and renders it in a still preview frame. A card shows the kind, the slots the
item serves in this env, whether this env's deployed commit holds it, and its size against the kind's
[budget](budgets.md). Filter by kind or search by name.

- **New UI** asks for the kind, the name and an optional starter (without one, the runtime, Preact or React, and the
  format, TSX or HTML), commits the scaffold to a branch (`ui_kit.create`) and opens the editor.
- **Create with agent** takes a prompt and an optional screenshot of your site (PNG, JPEG or WebP up to 2 MB), creates
  the item and opens the editor with the agent working on it; see [the agent](agent.md).

## Starters

Every kind's default UI as editable source plus six designs (Minimal, Soft, Glass, Bold, Compact, Playful), each
previewed live with its fixture over this env's look (`ui_kit.starters`). **Use** creates an item from one
(`ui_kit.create` with `starter`).

## Bindings

Which item serves each slot in this env, its variant mapping (to an experiment's or a flag's variants, see
[variants](variants-and-locales.md)) and the version the env's deployed commit holds (`ui_kit.bindings`). Unbind
from the row (`ui_kit.unbind`). Binding is audited and becomes an approval in protected envs.

## The editor

`/ui-kit/$itemId` opens the item's files on its branch as a working set:

- **File tree** with Add file; locales, variants and fixtures are folders like any other.
- **Monaco** for TSX, HTML, CSS and JSON, with the `@ket/ui-kit` types and Tailwind class completion inside class
  strings (the kit's `ket-*` look tokens first).
- **Compile** runs on the server 800 ms after an edit, or now with ⌘B / Ctrl+B. Diagnostics show as markers and in
  the problems list, next to the size meter with the module breakdown.
- **Save** (⌘S / Ctrl+S) commits the changed files to the branch (`ui_kit.update_files`).
- **Deploy** writes the saved files onto `env/<env>`; in a protected env it opens a deploy request instead.
- **Bind** picks the slot this item serves in this env and maps its variants.

The other views of the editor:

- **Locales**: a keys × locales matrix of `strings/<locale>.json` with missing cells marked, inline edit,
  placeholders checked against the default locale, RTL locales shown right to left. The wand on a locale drafts
  every missing key, the wand on a key drafts every locale that lacks it (`ui_kit.translate`); drafts land as
  unsaved edits to review before Save. A draft that changes placeholders or plural keys is rejected.
- **Variants**: the item's variants side by side.
- **History**: the commits that touched the item, each with its preview before and after and the code diff.
  Restore loads the old files into the editor as unsaved changes; saving makes the new commit.
- **Preview on my site**: signed preview links (`ui_kit.preview_link`, valid for the minutes you choose, at most 24 h) and the bookmarklet, see
  [preview](preview.md).
- **Get code**: the SDK snippet with `ui` enabled, `<KetUi slot=… />` for React apps, the CSP nonce option and a
  download of the item's files.

## Live preview

The right column shows the compiled working set in a sandboxed frame (an opaque origin with its own CSP, see
[CSP and SRI](csp-and-sri.md)):

- device: phone, tablet, desktop or Android webview, and rotation;
- light or dark, and the look's three inputs (accent, background, contrast) plus radius, previewed only;
- the state from `fixtures/*.json`, or worst-case data (long names, RTL text, empty values);
- the locale, with RTL locales mirrored;
- the host page behind the item: blank, a generic app layout, or your site's screenshot;
- motion: the preset, a cubic-bezier curve or a spring (stiffness, damping, mass), duration and stagger, stored in
  `ui.json` `motion`; Replay, slow motion (0.25×) and reduced motion;
- the log of the actions the UI called.

**Check accessibility** runs inside the frame: Ket's own checks (contrast of text over its real background in light
and dark, target size of at least 24 px, accessible names, alt text, dialog labels, the modal focus trap, reduced
motion) and axe-core, plus the compile diagnostics. Page-level axe rules (landmarks, a page heading, the document
title and language) are off because an item is a fragment of your page. **Show focus order** numbers the focusable
elements in tab order. Failing checks join the problems list, and **Fix with agent** sends them to the agent.

The look shown in the preview is not saved; the env look is edited in Settings → Feedback.
