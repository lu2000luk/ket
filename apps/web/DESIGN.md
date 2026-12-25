# Ket dashboard design guide

Binding for every dashboard change (Milestone F redesign, owner 2026-11-24: full redesign, Linear/Vercel-like look,
screenshot reviews). Sources: the F research in Ket's planning notes (craft rules from Refactoring UI, Geist, Carbon,
NN/G, GOV.UK, WCAG 2.2; patterns from Linear, Vercel, Sentry, PostHog, Plausible, Raycast, Langfuse/Helicone) and the
house skills in `.claude/skills` (read `emil-design-eng` first; `break-ui` for worst-case data).

## Product philosophy (owner, binding)

Taken from how Linear builds its product; every change follows these rules.

1. **Quality is the product.** A work tool feels good through hundreds of small details, each one finished. Ship a
   good feature or none: a half-built thing is worse than no thing.
2. **Have an opinion.** The tool decides how the work is done:
   - A rarely used field stays hidden until it is set, behind a `+` / "More" menu or a submenu (Linear's due date).
   - The size of an input says how much to write: a one-line update gets a comment-sized box, not a full editor.
   - Never ask for what the system can derive.
   - One responsible owner where the model has one.
3. **Tiny interaction details, everywhere** (each lives in a shared component, so every use inherits it):
   - Everything that opens grows out of what opened it: `transform-origin` follows side and align (down-right opens
     from the top-left, up-left from the bottom-right), a context menu from the pointer. It springs in and leaves
     quicker than it came ("Motion" under Tokens).
   - Every surface has a context menu with its fastest actions, and a "…" with the same list ("Context menus").
   - Submenus keep a safe triangle: moving diagonally toward an item low in the submenu never closes it (Base UI's
     `safePolygon` on `MenuSubTrigger`).
   - Every icon-only button has a tooltip naming the action plus its shortcut. The first waits (500 ms in content,
     200 ms on always-visible chrome: sidebar, top bar, toolbars); while one is open, or within 300 ms of it closing,
     neighbours open instantly. Text buttons whose label already says it get none.
   - Pickers open with the filter focused (type to filter, arrows move, Enter toggles, Esc closes); the selected
     items are grouped on top when the picker opens, and a toggle while it is open never moves a row.
   - Sidebar: the collapse icon animates to show its state; the resize edge shows a "drag to resize" hint and
     collapses on click; the tooltip shows the shortcut; sections the member owns get slightly stronger chevrons.
   - Keyboard: one action registry drives menus, the command palette and shortcuts, so an action shows its shortcut
     wherever it appears.
4. **Everything answers the hand.** The UI is playful but compact and professional: every microinteraction (press,
   toggle, open, close, a chip that appears, a number that changes, a copy) moves on one of three springs, so the app
   feels like one physical thing. Motion never costs time or place: it can be interrupted at any frame, it starts on
   the first frame after the input, nothing shifts the layout, and what is done a hundred times a day or by keyboard is
   there at once. `prefers-reduced-motion` turns it off.
5. **Themes from three inputs:** accent, background and contrast; every other token is derived with OKLCH math, so a
   personal theme can never look broken.
6. **Agents' changes are visible:** an object an agent changed shows a short summary of what changed plus a "Show
   changes" toggle that reveals the diff.

## Direction

Calm, dense, fast, keyboard-first. Neutral greys with one accent; structure from hairline borders and tone, not
shadows or color. Content is the brightest surface; chrome (sidebar, top bar, toolbars) is one step dimmer. Every
screen answers "what matters here" in one glance: one title, one primary action, one primary metric or list.
**No shadows anywhere** (owner, 2026-11-25): the UI floats by layout and tone. The app frame is the dimmest surface,
the sidebar sits on it, and the content is an inset panel; popovers, menus, dialogs, sheets and toasts float on one
brighter surface step plus a 1px border. The house skills in `.claude/skills` (`better-*`, `oklch-skill`,
`design-taste-frontend`) apply where they do not contradict this file; this file wins (no shadows, stone dark default,
this density).

## No useless text (owner rule, binding)

- **No description under page titles.** A page never explains what it is. A subtitle (`PageHeader description`) is
  only for live facts: counts, status, the branch/env/currency shown, an id. There is no default text anywhere.
- **Never repeat the page title** as a section or card heading; a page with one main block has no section heading
  (settings `Section` without `title`).
- **No roadmap or meta text** ("comes in a later version", "not available yet", "coming soon"). Hide the feature
  instead: an unbuilt nav item carries `unbuilt: true` in `lib/nav.ts` and stays out of the nav; its URL is not found.
- **No helper text that restates a label or the obvious.** Field and section hints only for formats, limits or
  consequences ("Shortening asks first", "at most 366 days").
- **Empty states:** one short line plus the action. **Dialogs:** no intro paragraph unless it states a consequence.

## Tokens (defined once in `src/styles.css` and the shared `packages/ui/styles/tokens.css`, used everywhere; no ad-hoc values in pages)

- **Spacing:** 4px grid. Within a group 8 (`gap-2`), between groups 16–24 (`gap-4`/`gap-6`), between sections 32
  (`gap-8`). Page padding 24 (16 below `lg`). The gap between groups is at least 2× the gap inside them.
- **Type:** Inter (opsz build, `font-optical-sizing: auto`) plus Geist Mono. Page title 20/28 600 (tracking
  −0.33px), section title 14/20 600 (−0.1px), body 13/20 400, meta 12/16 400 muted, micro 11/14 500 (+0.05px), KPI
  value 24/32 500 (−0.015em), mono 12/18 **weight 400 always** (styles.css forces it), for ids, keys, hashes, code and
  stack traces, never labels, headings, buttons or fact values. Weights 400/500/600 only. At most 3 sizes per view;
  empty-state and dialog titles are 14 at most (20 is the page title's). `tabular-nums` only on numeric content
  (`data-numeric`, numeric grid cells, KPI values, times): Inter's `tnum` widens hyphens in ids.
- **Color:** a 10-step neutral ramp with roles (100–300 backgrounds, 400–600 borders, 700–800 solids, 900 secondary
  text, 1000 primary text) plus `frame` (the app background), one accent, semantic success/warning/danger/info used
  only for status and always paired with an icon or text. Text ≥ 4.5:1, large text, icons, control borders, focus
  rings and chart marks ≥ 3:1, in light and dark and for every theme. Tokens are `oklch()` (`oklch-skill`). Dark mode
  is first-class: frame dimmest, content one step up, borders ≈ white 10–14 %. **Every color token is derived from
  three inputs** (background, accent, contrast; "Theming" → "Derivation" below); never hand-pick a color in a page.
- **Accent budget:** the brand color appears only on the primary button (≤ 1 per view), focus rings, checked
  controls, the selected KPI, chart series 1, `brand-subtle` selection and links in prose. Tab indicators, the active
  nav item, default badges and in-table links stay neutral.
- **Environment:** the env badge's dot carries the env color (production red, staging amber); no other env chrome (no
  top stripe).
- **Borders and elevation:** 1px hairline borders on cards, tables, toolbars; no card in card; **no shadows**
  (the theme's shadow scales are removed, so `shadow-*` utilities generate nothing; `ring-*` focus and selection
  rings are the only box-shadows). Floating layers use
  `bg-popover` (white in light, gray-200 in dark) with `border-popover-border` (gray-500 in dark). Overlays may dim
  with a subtle backdrop blur, nothing heavier. Toolbars and filter groups may float as pill groups (radius 6, border,
  surface tone).
- **Radii:** 4 (badges, kbd, menu items), 6 (controls, buttons, inputs; `rounded-lg`), 8 (panels, popovers, list
  rows; `rounded-xl`), 12 (KPI cards, dialogs, sheets, the content panel; `rounded-3xl`), full (avatars, pills). The
  house `rounded-md` is also 6 and `rounded-2xl` 8: use the names above.
- **Control heights:** 24 (xs), 28 (sm), 32 (default), 36 (lg), the same at every breakpoint; 44 hit area on touch
  (a pseudo-element, not a bigger control). Page-header and toolbar controls are 32; 36 only in auth, onboarding and
  page-level empty states. Table rows 36 default / 28
  compact (`--row-h`), table header 32, top bar 48, sidebar item 28–32, sidebar 224 expanded / 56 rail.
- **Icons:** Lucide only (brand logos of known products excepted, see "Selects with logos"), with one `<LucideProvider strokeWidth={1.5} nonScalingStroke>` in `routes/__root.tsx`: a
  1.5 CSS px stroke at every size (never a per-icon `strokeWidth`, never `absoluteStrokeWidth`). Whole-pixel sizes,
  no breakpoint size flips:

  | Context | Icon | Gap to label |
  |---|---|---|
  | Sidebar/rail row (28), top-bar buttons | 16 | 8 |
  | Buttons sm (28) / default (32) / lg (36) | 16 | 6 (8 at lg) |
  | Buttons xs (24), icon buttons in table rows | 14 | 4 |
  | Menu / select / input / combobox icons | 16 | 8 |
  | Beside 13px text in a table cell | 14 | 6 |
  | Badges, kbd, beside 12px text (KPI delta) | 12 | 4 |
  | Chevrons in triggers ≤ 24 / ≥ 28 | 12 / 14 | 4 |
  | Breadcrumb separator | 12 | 6 each side |
  | Empty state (40 tile; 16 without a tile in a widget) | 20 | – |

  Color: never dim an icon with `opacity-*`. Idle = `muted-foreground`; hover, active, highlighted = `foreground`; in
  a labelled button the icon takes the label color; icon-only ghost/outline buttons are muted until hover; disabled
  dims the whole control (64 %); status icons use their status token. Alignment: `inline-flex items-center` +
  `shrink-0`; beside multi-line text the icon sits in an `h-lh` box.
- **Motion:** three springs and one curve, never an ad-hoc `cubic-bezier` or duration. The springs are real damped
  springs written as CSS `linear()` by `packages/ui/scripts/springs.mjs` (duration and bounce mean what they mean in
  SwiftUI); change a number there and run it, never edit the block in `tokens.css`. A utility sets both the easing and
  the duration, and goes with the properties that move: `transition-[scale,opacity] spring-bouncy`.

  | Utility | Feels like | Use it for |
  |---|---|---|
  | `spring-snappy` (270ms) | arrives fast, a hint of overshoot | the default: thumbs (switch, tab, segment), dialogs, tooltips |
  | `spring-bouncy` (460ms, 10 % over) | playful, small things only | popups growing out of a trigger, checks, chips, icons, chevrons, a press letting go |
  | `spring-gentle` (450ms, never over) | a large surface settling | sheets, drawers, toasts, panels, disclosures, progress |
  | `ease-out` + `--duration-exit` (100ms) | gone | every exit; `--duration-fast` (120ms) for color on hover of a control |

  - **What moves:** `transform` (`scale`, `translate`, `rotate`) and `opacity`, never `transition: all`. Sizes only in
    `Disclosure`/`Accordion` and the sidebar's sections (a small subtree). Anything that would push its neighbours is a
    bug: reserve the space, or put the moving part on top.
  - **Interruptible:** CSS transitions with `starting:` for the entrance, not keyframes; a transition turns around from
    where it is. Keyframes are for a loading skeleton, and for a toast's nudge when it updates in place.
  - **Press:** the `press` utility (scale .96, springs back); `Button` has it, icon buttons press deeper. Anything else
    that is clicked and is not a row or a link takes it.
  - **At once:** keyboard actions (a menu or a drawer opened by keys, j/k, `data-instant` popups; `lib/input-mode.ts` keeps
    `data-input="key"` on the document for `in-data-[input=key]:`), the command palette, a tooltip
    after the first one, row and nav hover, focus rings, navigation tabs' text, live data and tables. A shortcut's
    result never waits for an animation.
  - **Exits** are shorter than entrances and never bounce.
  - Overshoot shows on what is small. A dialog or a sheet that bounces feels loose: `snappy` or `gentle` there.
  - `prefers-reduced-motion` cuts every animation and transition to 0.01ms in `styles.css`, once for the whole app.

## Layout

- **Shell:** the frame (`bg-frame`) holds the sidebar (rules below) and the content panel: 8 from the window edges and
  the sidebar, radius 12, a 1px border, one tone brighter (`bg-background`); below `md` the panel fills the window.
  Inside it, a top bar 48 with the breadcrumb (Org / Project / Env / Page, or the page's own crumbs), page actions
  and the "pin this page" button on the right. Cmd+K everywhere. Responsive: holds at 1280, 1024 and 768; the sidebar becomes
  a drawer below `md`; no horizontal page scroll at 375 (tables scroll inside their container).
- **Sidebar** (Linear/PostHog-like; `components/shell/sidebar.tsx`, nav data in `lib/nav.ts`):
  - *Surface:* directly on the frame (`bg-sidebar` = `frame`), no border; the content panel's edge separates them. No
    dividers between items, header or footer; grouping comes from spacing on the 4px scale.
  - *Top* (Linear's team row, then search + new): row 1 (32) is the project switcher (24 org tile, project name;
    the org in its tooltip) opening a searchable list of every org's projects, and on the same row the env as a
    compact badge (24: its colored dot and its name once, 12/500, no kind, no chevron; the kind in its tooltip and
    menu). Row 2 (28, a nav row): a quiet Search button (no border; icon in the nav icon column, "Search", one
    `⌘K`/`Ctrl K` keycap) and the `+` quick-create icon button (tooltip; new insight, SQL query, scratchpad, run an
    Op). The rail stacks the same order: tile, env dot, search, `+`.
  - *Nav:* Overview, then **Pinned** (only when something is pinned), then the sections of `lib/nav.ts`. Section
    headers are sentence case, 12px medium, muted, with a small chevron; a click (or ArrowRight/ArrowLeft on the
    header) collapses/expands. The state is stored per member (`ket:nav:sections:<member>`, every storage access in
    try/catch); sections may start collapsed (`defaultOpen`), but the section holding the current page always opens.
  - *Items* (matched to Linear at equal label cap height, 2026-11-25): rows 28 high with 1 between them, never
    squashed (`w-full shrink-0`, not `flex-1`, in a column); the highlight spans the row, 8 from the sidebar edges,
    radius 6; inside it 7 to the 16px icon box (≈ 8.3 to the stroke), 6 from the box to the label (≈ 7.3 from the
    stroke). Labels 13/500 on every row: inactive `sidebar-foreground` (muted), active and hover `foreground` on
    `sidebar-accent`; the icon always takes its label's color. Sidebar icons draw 1.75px (a `LucideProvider` around
    the sidebar; menus opened from it reset to the global 1.5). No accent bar, no colored icons; an optional
    right-aligned count (`NavLink count`). No nested rows (owner 2026-11-30): a sub-page is a tab on its parent
    page (Feedback: Inbox | Clusters; Repository: Code | Deploy requests), listed in the parent item's `also`
    paths so the parent stays current and pins of the sub-page keep the parent's icon. The current item is the
    longest matching path.
  - *Section headers:* 28 high, 12/500 `muted-foreground` (foreground on hover), text starting where the row icons'
    strokes start (8 inside the row), a 12px chevron 6 after the text; 16 between sections (a group's `pb-4`).
  - *Other rows on the same grid:* the search row's icon and the nav icons share the 7 inset; the 24 org tile
    sits 3 in, so its center lines up with the 16 icons; the rail keeps 32 squares centered in
    56.
  - *Pins:* a hover pin button on every item and the top bar's pin button for any page (saved insight, flag, …);
    pins are stored per member and project as paths below the env (`ket:nav:pins:<member>:<project>`), so they follow
    an env switch.
  - *Bottom:* Help and docs menu (documentation, keyboard shortcuts, what's new, version, source code for AGPL §13),
    the member row (avatar, name; menu with account, shortcuts, theme, sign out), a light/dark toggle and the rail
    toggle.
  - *Width and edge:* the right edge (`SidebarEdge`, a focusable separator) shows a 2px hairline and a "Drag to
    resize, click to collapse `[`" tooltip that follows the pointer after 200 ms; dragging sets 200–360
    (`ket:panel:sidebar:w`, default 224), a click without moving toggles the rail, ArrowLeft/Right resize by 16 and
    Enter toggles. The footer toggle's chevron turns 180° between collapse and expand (`spring-bouncy`).
  - *Own sections:* sections the member owns (Pinned, the account sidebar) pass `NavGroup own`: the chevron is
    foreground at a 2.25 stroke instead of muted.
  - *Rail:* `[` or the footer button collapses to a 56px icon rail (`ket:panel:sidebar`); items keep their names as
    accessible labels and show tooltips on the right (with their `G` shortcut); each section becomes one icon that
    opens a flyout menu of its items. Below `md` the full sidebar is a left drawer.
  - *Keyboard:* Tab reaches every row; ArrowUp/ArrowDown/Home/End move between visible rows (collapsed rows are
    skipped), Enter opens; `:focus-visible` rings are inset in the sidebar (rows are full-bleed).
  - *Motion:* section collapse animates grid rows + opacity on `spring-gentle` (a small subtree), its chevron on `spring-bouncy`;
    none on keyboard toggles.
  - *Context menu:* a nav link offers Open in new tab, Copy link and Pin (or Unpin).
  - *Data:* the env nav comes only from `lib/nav.ts` (sections, items, perms, `g` keys, `also` paths); area pages add
    their item there and the layout, rail, palette, shortcut sheet and breadcrumb follow. Org and account pages
    pass their own `NavGroup`/`NavLink` children.
- **Page contract:** every route renders `<Page>` with `<PageHeader title description? (live facts only) meta? actions? overflow? tabs?
  breadcrumb?>` and then sections. Every page uses the full width: `Page` has no width cap, and two different max
  widths on one page are a bug. Readable widths live inside: prose `max-w-prose`, form fields in a field grid,
  short inputs (numbers, selects) sized to their content.
- **Page header:** title 20, an optional live-fact subtitle 13, meta 12 with `·` separators and at most one badge, 4
  apart. Actions sit right, vertically centered on the title's 28px line, 8 apart, 32 high; destructive and rare
  actions go in the trailing "…" (`overflow`, an `ActionList`), never as loose red text; a right click on the header
  opens the same list, and "Copy link" is always its last item. The path shows once: `breadcrumb` crumbs go to the top bar (they replace the area label there), never again in
  the page. Tabs 16 below the header, toolbar 16 below the tabs, content 16 below the toolbar.
- **Lists → detail:** row click opens a right-hand drawer for quick look; entities also have a full page
  (`DetailLayout`: main column + a sticky 320 facts sidebar that moves above the content below 1024; facts as
  `FactsList` label/value rows, label 12 muted, value 13 regular, 28 high, no divider per row, mono only for ids).
- **Copyable values:** every value people paste elsewhere (ids, slugs, keys, URLs, SHAs, request/trace ids) is a
  `CopyValue` (components/ui/copy-value.tsx): the copy icon shows on hover of the value, its facts row
  (`data-copy-row`) or its table cell, and on keyboard focus; tooltip "Copy", then a check and "Copied" (announced).
  Every `Mono` copies by default; pass `copy={false}` for display-only mono text or inside a link/button, and
  `copy={fullValue}` when the text is shortened (a short SHA).
- **Builders** (insight, SQL, script test): `BuilderLayout`, a 360 config column that scrolls on its own and a sticky
  result; below 1024 the result goes first. Config rows are inline (`A [event ▾] [Total count ▾] [+ filter] [⋯]`, 32
  high); nested groups use a gray-200 fill or a hairline divider, never another bordered card. Inline edit for single values, a sheet for entities with > 3 fields, a modal
  only for short confirmations.
- **Overview pages** lead with a KPI strip (each KPI: label, value, delta vs previous period, sparkline); clicking a
  KPI drives one large chart; then compact "top" lists and recent activity. The Overview is a view (owner item 3o,
  `components/dashboards/view-grid.tsx`, `widgets.tsx`): its blocks are widget tiles on the dashboard grid, each a
  `Panel` with the 44 tile header (title, "View all", the tile menu). "Customize" (outline, from `md`) puts the grid
  in edit mode: tile content is inert under a dashed outline and a small popover-surface toolbar (drag handle with
  arrow keys, ⋯ size and move, remove with Undo), a resize corner from `lg`, and one floating save bar (Discard,
  "Save for me", "Save for everyone" primary for `insights:admin`). A personal layout shows a "Personal" badge.

## Components

- **Buttons:** heights 24/28/32/36 with padding-x 8/10/12/14 and gap 4/6/6/8; text 12 at xs, 13 at sm/default, 14 at
  lg. Variants: primary (brand, ≤ 1 per view), outline (page background, gray-500 border, hover gray-200), ghost,
  destructive (confirm dialogs and the danger zone only). Text links inside panels ("View all", "Clear") are ghost
  24/28 buttons. A loading button keeps its width.
- **Inputs:** 32 (28 dense), padding-x 10, 13px text, page-background fill (never lighter than the container in dark),
  border `input` (gray-600, ≥ 3:1, owner ruling), placeholder gray-600 and examples only. Labels 13/500
  `muted-foreground`; a label wrapping a checkbox, radio or switch is 13/400 foreground. Select triggers look like
  inputs with a 14 muted chevron; textareas pad 8/10.
- **Tabs (navigation):** underline only: a 36 row with a full-width bottom border, items 13/500 muted, gap 20, active
  = foreground + a 2px neutral indicator, one row that scrolls sideways (never wraps). `TabsList` and `PageTabs` do
  this by default; no pill tabs.
- **Segmented control (view modes, and short fixed choices such as a key's expiry):** 2–5 options; a gray-200 track with 2px padding, items 24 (28 total),
  padding-x 10, 12/500, radius 4; the active thumb is the page background with a gray-400 ring (gray-400 fill in dark)
  and slides on `spring-snappy` (`SlidingIndicator`). `<TabsList variant="segmented">` gives the same look.
- **Badges:** 20 high, padding-x 6, 12/500, radius 4; default is neutral (gray-200 fill), tones are semantic fills
  (8 % light / 16 % dark). At most one status badge per row (lifecycle); priority and level are an icon or dot + text;
  tags are borderless muted chips; never the same badge on every row.
- **Menus:** popup padding 4, radius 8, 180–320 wide; items 28, padding-x 8, gap 8, 16 icons muted (foreground when
  highlighted), shortcut hints right (`MenuShortcut` with `shortcutText(id)` from the registry); full-bleed
  separators; destructive items last; submenus keep the safe triangle. A menu of actions is an `ActionList` (below);
  `Menu` itself is for choices: filters, "Add …", a radio group. **Tooltips:** 12px, padding 4/8, radius 6,
  max 280; the label then the shortcut in muted text. 500ms before the first in content, 200ms inside `ChromeTips`
  (sidebar, top bar, DataGrid toolbar), then neighbours open instantly for 300ms (root `TooltipProvider`, `TIP_DELAY`). An icon-only
  `Button` (`size="icon*"`) shows its `aria-label` as the tooltip by itself (`shortcut="<action id>"` adds the keys and
  `aria-keyshortcuts`, `tooltip={false}` opts out, `title` is replaced); other icon-only controls wrap in `Tip`.
- **Context menus** (`components/ui/action-menu.tsx`): right click, long press, Shift+F10 or the Menu key on a surface
  opens its actions. The page writes one `ActionList`; `ContextMenu` draws it at the pointer and `ActionMenu` draws it
  under a "…", so **everything in a context menu is also reachable without it**: never an action that only a right click
  finds. A small plain table uses `ActionRow` instead of `TableRow`: `actions` are the row's buttons and its context menu.
  Plain copying of a value that can be read or selected is the one exception (chart points, JSON, code lines).
  - *Order:* the most used action first, nearest to the pointer (the time to hit a target grows with its distance), then
    groups of related ones, copying, and destructive actions last behind a separator (`actionGroups` puts them there).
    At most about 12 items and three groups; more goes in one level of submenu of at most about 8 items. The order
    never changes with use: people hit items from memory.
  - *Items:* a verb first ("Duplicate", "Copy link"), the same words as the button elsewhere, a 16 icon, the shortcut
    when it has one. "…" at the end only when it needs more input. A toggle has `checked`; choices of one setting are a
    submenu (Size, Mute).
  - *Unavailable:* leave out what can never apply to this object or this member. Keep, disabled, what cannot run right
    now, with the reason: `disabled: "Pause it first"` shows under the label.
  - *Destructive:* `destructive: true` must say how it is guarded: `confirm: {title, description, typed?}` asks (typed
    when it cannot be undone), `"dialog"` when `onSelect` opens the page's own dialog, `"undo"` when it is reversible and
    its toast offers Undo. A costly action that is not destructive can take a `confirm` too.
  - *The browser's menu* stays on text fields, selected text, Shift+right click and wherever there is no action.
  - *Nested surfaces:* the innermost wins. A card or chart in a dashboard tile adds the tile's list after its own
    (`CardActions`).
  - *Where they are already:* `DataGrid` rows (`rowActions`), `ListRow` (`actions`; a row in a link offers the link's),
    `PageHeader`, `PageTabs`, sidebar links, dashboard tiles, `KpiCard`, chart points (`PointMenu`), JSON and code. A
    page passes its actions to those and never writes a `Menu` with an ellipsis.
- **Selects with logos:** options for a known set of products or brands show their logo (DB connector kinds,
  export destinations, alert channels, AI providers, SQL dialects; value types get Lucide type icons):
  `SelectItem icon`, the selected option's check takes the icon's place (no extra column), `SelectIconValue` shows
  the selected icon in the trigger. Logos come from `components/brand-icons.tsx` (`kindIcon`, simple-icons paths,
  CC0) in `currentColor`, monochrome like every icon; `BrandIcon brand` paints the official color only where
  recognition needs it (none today). A brand simple-icons lacks (Slack, Microsoft Teams, OpenAI, AWS S3, Azure,
  Twilio, Standard Webhooks) keeps a neutral Lucide icon on purpose: those marks are withheld from simple-icons at
  their owners' request, so we don't redraw them. Wherever such a value is shown (list cells, detail headers, fact
  lists, badges) it is `KindLabel` (`components/kind-label.tsx`: logo + cased label, "PostgreSQL" not "postgres"),
  and its select takes `kindOptions(set)` from the same registry, so the two never drift. `brand-icons.tsx` is a lazy chunk shared by the routes that use
  it; keep it out of the entry: a route file exports only `Route` (helpers that tests need live in components/lib,
  since anything else a route file exports stays in the entry bundle with its imports).
- **Pickers** (`components/ui/picker.tsx`, every pick-from-a-list control: members, environments, event types,
  surfaces, variants, cohorts, columns): a select-like 32 trigger (selected labels, "+n" after two) opening a popup
  with the filter focused; type to filter, arrows move, Enter toggles (`multiple`) or picks, Esc closes; selected
  options are grouped on top when it opens (`pickerOrder`) and never move while it is open; `max` disables the rest.
  Free-text inputs with suggestions stay `Autocomplete`; two or three fixed settings stay checkboxes. Cut-off: a list
  whose length grows with the user's data (flags, cohorts, members, events) is a `Picker`; a fixed list of up to about
  8 options stays a `Select`. A long fixed list that needs search (permissions) is a `Picker` too: `group` on its
  options lists them under area headings, and `chips` shows a multi-select's choices as chips in the trigger (the
  key grant editor's permission and scope pickers). Git refs and the scope switcher keep their own grouped menus.
- **Keyboard:** `lib/actions.ts` is the one action registry (id, label, keys). `useHotkeys` binds from it, the
  command palette, the shortcut sheet, menus (`MenuShortcut`) and tooltips (`shortcut`) show its keys; add an action
  there, never a key handler or a hard-coded hint elsewhere.
- **Dialogs:** `size` sm 400 (confirm) / md 560 (form, default) / lg 720 (diff, JSON, multi-step); max 85dvh with a
  scrolling body; header padding 20 and a 14/600 title; footer 12/20 on gray-200, buttons right, primary last.
  **Drawers:** `SheetPopup size` sm 480 / md 560 / lg 720 (never closer than 48 to the left edge); a sticky 48
  `SheetHeader` that takes `onPrev`/`onNext` (buttons + j/k). Overlays contain their scroll (`overscroll-behavior`).
- **Tables:** sticky 32 header (12/500 muted on gray-200), cells padding-x 12 (16 on the first and last), rows 36 for
  one line and 48 for two (`DataGrid lines={2}` + `TwoLine`), never three; instant hover, inset focus ring, keyboard
  row focus (j/k, Enter opens), first column a readable name, numbers right-aligned with tabular figures and units in
  the header; the row's actions in its menu (`rowActions`), drawn by the grid as the context menu and a trailing "…":
  Open and Open in new tab first, then the page's, then Copy link and Copy ID. The "…" stays pinned while the columns
  scroll under it; a row with nothing but Open and Copy shows it on hover, focus and touch only. At most one button stays
  visible in a row, for the thing that row waits for (Retry on a failed run, Download on a finished one); truncate with
  the full value on hover (`Truncate`, never numbers); relative times with the absolute time on hover; column visibility; no clipped columns at 1024/1280 (truncate, hide low-value columns or scroll
  inside the grid).
- **Activity lists** (not data grids): `ListRow`, min 48, radius 8, instant hover fill, a one-line title that
  truncates, badges 20; `actions` gives it a context menu and a "…" on hover.
- **KPI card:** a bordered card on the surface tone, radius 12, padding 16, hover fill 3 % ink; label 12/500 muted
  with an optional 16 icon; value 24/500 tabular; a delta pill 20 high, 12px (green on faint green when good, red on
  faint red when bad, `higherIsBetter={false}` inverts); a full-width 32 sparkline (accent stroke 1.5, area 28 % → 0,
  end dot r 2.5). Cards 12 apart, 4 per row from 1024, 2 from 640; the selected card gets a brand border. A
  value that changes rolls only the digits that differ (`NumberRoll`). Its menu: Show in chart, the page's `actions`,
  Copy value.
- **Charts:** horizontal gridlines only, 1px dashed at ~7 % ink; 11px axis labels; area and bar charts start at zero
  (a line may fit its data, without fill); at most 7 x labels on one row (hours within 2 days, days within a year,
  then months); 3–5 y ticks; series 2px, monotone spline; area fill 30 % → 0 gradient; stacked areas 80 %; bars at
  most 46 wide with a small top radius; ≤ 6 series from `--chart-1…10` (series 1 = accent; the same order in every
  theme); the legend top-left under the title (8px swatches, radius 2.5, 12px text, click toggles); the tooltip on
  the popover surface with a border, radius 8, 12px, snapping to x with every series; previous period dashed;
  timezone in one footer line; "view as table"/CSV; no decorative animation. A right click on a bucket, bar, step or
  cell opens its menu: what a click does, then Copy value and Copy label. Loading is `ChartSkeleton` (dashed grid
  + pulsing path), never a spinner.
- **Filters:** chips, URL-synced, visible active state, "Clear all"; the time-range picker sits top right.
- **Forms and settings:** a responsive grid, never one narrow column. Section cards flow in `SettingsGrid`
  (`components/settings/kit.tsx`: auto-fit columns of at least 28rem, so 1 column narrow, 2+ wide, and a card alone
  takes the whole row); a card holding a table, list, editor or pattern list spans the full row (`Section wide`, or
  automatically when it holds a table). Inside a card the fields sit in a field grid (2-3 columns of short fields as
  the card widens, long fields such as lists, JSON and code on a full row; `SettingsForm` does it). One save bar per
  form, as wide as its card (a page-level sticky bar spans the page). Labels above, hints only for formats, limits or
  consequences (a default goes in the placeholder), "(optional)" instead of asterisks, validate on blur with specific
  messages, sections with a title above (none when the section is the page's one block), optimistic toggles with
  rollback.
- **States:** loading shows nothing under ~200ms, then a skeleton shaped like the final layout; stale data stays
  visible while refetching. Empty states are one short line plus one action (a button or a code snippet), distinct
  for first-run, no-results and error. A first-run empty list offers its create action once: the empty state's
  button (`EmptyState firstRun`), and the page's header create button, wrapped in `HideWhenEmpty`, steps aside while it shows (the page counts its first-run empty states through context). Every create button ("New …", "Add …") carries the Lucide `Plus`. Page level: a 20 icon in a 40 tile, a 14/600 title, max 360 wide. Inside a
  widget (`widget:` variant = in a `Panel`, card or table cell) the empty state keeps the widget's normal height: a
  16 muted icon without a tile, a 13/500 title. Errors are per widget with Retry and copyable details.
- **Errors say what happened, why and how to fix it.** Every error code has a cause and a fix (a command, a setting, a
  page of the dashboard or a docs page): `Ket.Error.Fixes` on the server, `CLIENT_ERRORS` in `@ket/api`, and
  `lib/errors.ts` for what only the dashboard knows. A screen never writes its own: it shows the error through
  `QueryError`, `ErrorFix` or `toast.error`, which draw all three. A Ket that does not answer is one lasting toast
  (`lib/reachability.ts`) that names the address, probes, and refetches what failed when Ket is back.
  `node scripts/ci/error-fixes.mjs` fails on a code without a cause and a fix.
- **Dangerous actions ask.** Anything that deletes, revokes, stops or publishes goes through `ConfirmDialog` (or a
  menu entry's `confirm`), whose text names what is lost and whose button names the action ("Delete flag", never "Confirm"); what cannot be undone and is large asks for the typed name.
  An undo toast instead of the question only where Undo restores everything. `src/test/destructive.test.ts` reads the
  risky Ops from the registry (`RISKY` in `ops.gen.ts`) and fails on each call of one that does not ask.
- **Layout shift: none.** What is there stays where it is. A skeleton is an `aria-busy` box that holds its place from the
  first frame (only its bars wait 200 ms); from the second visit it is exactly as tall as the content was
  (`lib/held-heights.ts`, installed on `<main>` and the agent panel, nothing to call), and gone when nothing came. On a
  first visit the sections under one of unknown height wait for it, at most 1.2 s (`shows-in-order`, on `Page`,
  `DetailLayout` and `SettingsGrid`; add it to any other stack of loading sections). A chart loads as `ChartPanelSkeleton`. A block that a
  page may or may not have (an agent's change, a warning) needs a placeholder too: an empty `<div aria-busy="true" />`
  while its question is open, or it sits after the content or floats. A list outside `<main>`, or a name that a filter or
  a menu shows before its answer, is the one of the last visit until then (`useRemembered`). A control whose label
  changes (Save, Saving) keeps its width.
- **Avatars and entity icons:** an uploaded image wins; otherwise a generated DiceBear "glass" icon, rendered locally
  (`lib/identicon.ts`: `createAvatar(glass, { seed })` → data URI, style module lazy-loaded, LRU per seed and size;
  never the DiceBear HTTP API). Seeds are trimmed and lowercased: people by display name, else email, else id
  (`personSeed`), so one person has one icon everywhere: where only a member id is known use `MemberAvatar`
  (`components/member-avatar.tsx`), which reads the name and email from the cached `members.list` and seeds by the id
  only for deleted members (or when members are not readable); orgs and projects by name. People are circles (`PersonAvatar`, `AvatarFallback seed`), orgs and
  projects 6px-radius squares (`EntityAvatar shape="square"`). Sizes 16 (inline in tables, logs, lists), 20 (list
  rows), 24 (sidebar, switcher, headers), 32 (profile); a 1px inset outline at black/white 10 % keeps the edge on both
  themes, no shadow. Initials are only the accessible text (and show until the style loads). No letter tiles.
- **Entity icons** (owner item 3n): dashboards, insights, flags, experiments and event definitions may carry an
  icon (`components/icons`). `EntityIcon` draws an emoji as a self-hosted Twemoji SVG (`/emoji/<codepoints>.svg`,
  never a CDN or the system font unless the file is missing), a Lucide icon by name in a theme color (the chart
  series, brand or a status token; a lazy chunk with the installed set), or an uploaded image; without one, `kind`
  draws the area's nav icon, muted, so a list keeps one icon column. Sizes: 16 in lists, menus, options, pins and
  the palette, 14 in breadcrumbs, a 40 square left of the page title (`PageHeader icon` = `EntityIconButton`: 32
  emoji/image, 24 Lucide, 20 muted fallback). The title icon opens the picker (`icon-picker-panel.tsx`, a lazy
  chunk, after Notion's): tabs Emoji | Icons | Upload and Remove; the filter is focused and keeps focus (arrows
  move the active cell, Enter picks, Esc closes; Left/Right move the caret until a cell is active); Random and the
  skin tone (Emoji) or the color (Icons) sit right of the filter; Recent (per member, this browser) leads, then the
  groups, with a bottom category bar that jumps and marks the group in view; rows are virtualized. The picker's
  emoji come in one chunk per group (and per skin tone) as data URLs, and the Lucide set is one chunk of icon data
  (`icon-sets.ts`), never a request per glyph. A pick shows at once (an upload as the file itself), saves through
  the entity's update Op, stays until the entity's refetch brings it, and rolls back with a toast when it fails. Every picker or select that
  lists these entities shows the icon before each option and in the trigger (`PickerOption icon`,
  `SelectItem icon` + `SelectIconValue`, `Choice iconOf`, `SuggestField icons`), and a pinned page keeps its
  entity's icon.
- **Status:** one `StatusBadge` (dot + label) per row, for lifecycle state; never color alone.
- **Details:** focus rings are 2px `ring` at offset 2 on page controls and inset inside tables, lists, menus and the
  sidebar (styles.css does it for `table`, `[role=grid|listbox|menu]`, `[data-slot=sidebar|list]`); row hover is
  instant; scrollbars are thin everywhere, with a stable gutter on `#main` and `[data-slot=list]`; `::selection` is
  the accent at 28 %.
- **Code and logs:** Monaco themed to the tokens (both modes); logs and stack traces in mono 12 with line numbers,
  level colors, sticky filters.
- **JSON** (`components/ui/json-inspector.tsx`, owner 2026-11-30): every JSON value shown to people is a
  `JsonInspector`, never `JSON.stringify` in a `<pre>`. It looks like the Chrome devtools inspector: collapsible
  objects and arrays, a one-line preview (`{a: 1, b: "x", …} 12 keys`, `(3) [1, 2, 3]`), keys / strings / numbers /
  booleans in the derived `syntax-*` tokens (null and undefined muted), children rendered only when opened and in
  ranges of 100 (`[0 … 99]`) for long collections, strings cut at 500 characters with a "… n more" button. Keyboard:
  the tree pattern (arrows, Home/End, Right opens or enters, Left closes or goes to the parent, Enter toggles), `C`
  copies the focused value, `P` its path (`a.b[0]["x-y"]`), both also in its context menu. `framed` (default) is
  the bordered block with a copy button (bodies, payloads, settings JSON); `framed={false}` is the bare tree for a log
  line, table cell or diff side. Log lines go through `JsonText`, which turns the JSON inside the text into trees.
- **Run consoles** (the scratchpad, owner 2026-11-30): one toolbar on the editor (file tabs left; mode switch, `⋯`
  for rare settings, then Run right), one output surface with a single filter (`All · Logs · Calls · Errors`). Rows
  are Chrome-style: the offset from the run's start, a 12 icon, the content; warnings and errors tint the row, the
  returned value is the last row, and the outcome and times appear once, in the output header. No level column, no
  run id, no banner repeating what a control already shows.
- **Model comparison** (the AI playground, owner 2026-11-30): a builder whose result side is one column per model
  (1–4). The column header is the model picker (`ModelCombobox` with `recentKey`: the member's recent picks first);
  an empty column offers recents and aliases as one-click rows, a picked one the catalog facts (name, context,
  prices) until it answers. Answers stream in; the stats row (latency, TTFT, tokens, cost) and the actions
  (Continue, Request log, `⋯` for the rare ones) appear once a result exists; changing the model after a run dims
  the stale answer. Parameters show only what the chosen models' capabilities take, naming the models that ignore
  one; the rare ones sit behind `+` chips.
- **Disclosure** (`components/ui/disclosure.tsx`): the one show/hide block, never a native `<details>`. A button with
  a 14 chevron (12 on triggers under 28) that turns 90°, the focus-visible ring (2px, offset 2), and a panel that
  opens by height (grid rows + opacity on `spring-gentle`, the chevron on `spring-bouncy`; instant on keyboard toggles). The
  panel mounts on first open and stays mounted, inert, while closed.
- **Agent panel:** right-hand panel; proposals shown as diffs or Op previews with Approve/Reject, a visible run
  timeline, undo for applied actions. The agent lives only in this panel: there is no agent page or nav item.
  - The header's History button opens the conversations popover: the search focused (server-side title search),
    a status select and a Mine toggle, the runs newest first, more pages as the list scrolls.
  - Expand turns the panel into the wide view, in the content panel's place (same inset frame): Conversation (the
    thread at 820 max with the run's facts and Share in a 320 column), Timeline and Audit tabs. Collapse, closing
    the panel or going to another page leaves it.
  - Anything that links to a run (the agent change line, the audit log entry, an embedded helper's Expand) opens
    the panel on that run instead of a page. `/agent` and the old `/agent/$runId[/timeline|/audit]` URLs open the
    panel (a run in the wide view, on that tab) over the environment's overview.

### Opinionated forms

The form decides how the work is done (owner, Linear pass). Rules for every create/edit form and dialog:

- **Create in place.** A picker that offers "New …" opens that form in a sheet or dialog over the current one and
  selects the result where it was asked (`MetricSheet`, `CreateFlagDialog`, `AliasSheet` take `onCreated`); it never
  navigates away, so the half-built form survives.
- **Errors with an obvious fix carry the fix.** The server tags the error with `details.reason`; `components/error-fix.tsx`
  maps the reason to a fix button and the screen passes the handler (`ErrorFix error fixes`). Messages are in user
  words ("Rule 2 must split traffic…").
- **Rare fields are hidden until set.** A field most people leave empty sits behind a `+ <label>` chip
  (`components/optional-field.tsx`: `OptionalFields` around `OptionalField label set`); the chip row comes last,
  opened fields stack above it, focused. `set` is true when the field has a value, and also when it is invalid, so
  an error is never hidden. Hidden fields stay mounted (`hidden`), so defaults still reach `FormData`.
  `SettingsForm` takes `optional: true` on a `FieldSpec` for the same thing.
- **What counts as rare:** descriptions, tags, references, notes and commit/deploy reasons; tuning numbers with
  good defaults (pool size, timeouts, concurrency, poll interval, path prefixes, CSV column); expiry and deadline
  dates that default to "none" or a legal default; secondary switches whose default is right for most (permanent
  flag, client-visible, hidden from pickers, digests, sample previews, key surfaces and IP allowlists). The fields
  that define the object (name, type, kind, target, value, rules) are always visible.
- **Derive instead of asking.** Keys and slugs come from the name and show under it in mono; the key input is
  behind its chip (opened automatically when the derived key is invalid). A git remote's kind comes from its URL,
  a CSV's delimiter from its header line; the picker is a chip for when the guess is wrong.
- **Size says how much to write.** Names, keys, reasons and references are one line (`Input`). Descriptions,
  notes and comments are a two-line `Textarea rows={2}` that grows; `rows` sets the starting height (the
  textarea uses `field-sizing: content`, which would otherwise ignore it). Only long content gets a big box: code,
  JSON, CSV and allowlists (`rows` 6–14).
- **One responsible owner** where the model has one (flag owner): a single member, never a list.
- Inline toolbars (filters, upload rows, one-field action rows) stay flat: no chips there.

## Theming

A theme is three inputs: a **background** (the content surface, an OKLCH color), an **accent** (an OKLCH color) and
a **contrast** (0–100, default 30). Everything else is derived from them (`src/lib/theme-derive.ts`), so a personal
theme cannot break contrast or look muddy. There are two themes, light and dark: the mode (light/dark/system,
`ket:theme`) picks one. Each is stored as its triple (`ket:theme:light`, `ket:theme:dark`, JSON) plus its derived
variables (`ket:theme:<slot>:css`) that `public/assets/theme.js` puts on `<html>` before first paint; `lib/theme.ts`
does the same afterwards. Stored per browser (no member-preference Op exists yet). The defaults (`DEFAULT_LIGHT`:
Ket's cool near-white with indigo; `DEFAULT_DARK`: stone with indigo) are written in `packages/ui/styles/tokens.css` (shared with the docs site) between the
`derived` markers, and a test fails when they drift from `derive()`.

- **Presets** are just triples (`PRESETS`): Light, Dark, Paper, Mint, Light high contrast, Midnight, Graphite, Plum,
  Dark high contrast. Picking one fills the theme of its kind (a light background → the light theme) and, unless
  the mode is system, switches the mode to it.
- **Account → Appearance:** mode, the preset grid, then Customize: which theme to edit (Light/Dark), background and
  accent (native picker + `#rrggbb`), the contrast slider, a live preview drawn with the edited theme's tokens, and
  Reset (back to that theme's default). Edits to the active theme also apply to the whole app at once. The member
  menu offers the mode and the presets.

### Derivation

All math is OKLCH; contrast is WCAG 2 on the sRGB result; every color is gamut-mapped by lowering chroma at the same
L and H (CSS Color 4). TS rather than CSS relative colors because the guarantees need a search on L.

1. **Background → kind and surfaces.** L < 0.5 is a dark theme. Its L is clamped to 0.9–1 (light) or 0.12–0.3
   (dark) and its chroma to 0.04, so there is no muddy middle and no loud surface. The ramp is the background plus a
   lightness offset per step (light: frame −0.029, 200 −0.018, 300 −0.035, 400 −0.065, 500 −0.113, 600 −0.371, 700
   −0.549, 800 −0.717, 900 −0.492, 1000 −0.781, popover +0.009; dark: frame −0.031, popover/200 +0.038, 300 +0.064,
   400 +0.09, 500 +0.143, 600 +0.342, 700 +0.375, 800 +0.691, 900 +0.531, 1000 +0.807), the offsets taken from the
   hand-tuned ramps they replace. Hue is the background's on every step (no drift). Chroma is the background's plus a
   per-step multiple of it, the multiple acting fully only up to 0.002 (light) / 0.006 (dark), so the mid tones
   carry the tint without a tinted background turning borders into colors.
2. **Contrast → spread.** Every lightness offset (ramp, accent text and ring, status text) is multiplied by
   `spread(contrast)`: 0.6 at 0, 1 at 30, 2 at 100 (linear between).
3. **Minimums, held by moving L away from the background** until met against frame, 100, 200, 300 and popover:
   900 and 1000 ≥ 4.5:1; 600 (control borders), 700, 800 ≥ 3:1. 400/500 are hairlines with no minimum.
4. **Accent.** The fill (`brand`) is the accent, moved until it separates from the background (≥ 1.5:1). Its label
   (`brand-foreground`) is white or the theme's ink (1000 in light, 100 in dark), whichever needs the smaller L move
   of the fill to reach 4.5:1. `brand-text` = accent L −0.043 (light) / +0.207 at 72 % chroma (dark), ≥ 4.5:1;
   `brand-ring` = the fill (light) / +0.134 at 85 % chroma (dark), ≥ 3:1. `brand-subtle`, selection (28 %) and the
   focus ring follow by `color-mix`/role mapping.
5. **Status** (success 149°, warning 58–84°, destructive 25°, info 258°): fixed hues and per-kind L/C (one color,
   one meaning), fills held ≥ 3:1, `-foreground` text = fill + its offset × spread, ≥ 4.5:1.
6. **Charts:** series 1 is the accent (indigo when the accent is gray, chroma < 0.03), 2–10 fixed hues in the same
   order in every theme, each held ≥ 3:1.
7. **Not derived:** env colors (production red, staging amber) stay fixed, they mean the same everywhere.

`src/lib/theme-derive.test.ts` sweeps background L 0–1 × 6 hues × 3 chromas × 5 contrasts and accent L × 8 hues × 3
chromas on 5 backgrounds, plus every preset, and asserts the minimums above, the accent label ≥ 4.5:1 and every token
in gamut. Change an offset or rule only with that test green and the light and dark screenshots looked at.

## Building blocks (as built, Milestone F)

Tokens live in `src/styles.css` and come out as utilities: type `text-title` / `text-section` / `text-body` /
`text-meta` / `text-micro` / `text-kpi` / `text-mono` (`text-sm` is the 13/20 body size too); ramp `bg-gray-100` …
`text-gray-1000`, `bg-frame`; accent `bg-brand`, `text-brand-text`, `bg-brand-subtle`; floating layers `bg-popover`
+ `border-popover-border`; semantic `success` / `warning` / `destructive` / `info` (`-foreground` for text); radii
`rounded-sm` 4, `rounded-lg` 6 (controls), `rounded-xl` 8 (panels, popovers), `rounded-3xl` 12 (KPI cards, dialogs,
sheets, content panel); no shadow utilities; the `widget:` variant for compact blocks inside panels; `ease-out` is
`--ease-out`, durations `--duration-fast` 120 and `--duration-exit` 100; motion `spring-snappy` / `spring-bouncy` /
`spring-gentle` and `press`;
control heights `--control-xs…lg`, `--row-h`, `--topbar-h`, `--sidebar-w`, `--sidebar-rail`. The coss role variables
(`--background`, `--border`, `--muted-foreground`, `--primary` = brand…) map onto the ramp, so house components follow.
The contrast targets are held by `derive()` and swept by `theme-derive.test.ts` ("Theming" → "Derivation").

- `components/page.tsx`: `Page` (full width, never capped), `PageHeader` (title, live-fact description, meta,
  actions, `overflow` action list, tabs, breadcrumb → top bar), `PageTabs`, `Breadcrumb`, `Section`,
  `SectionHeader`, `Panel` (the one card surface), `FactsList`, `DetailLayout`, `BuilderLayout`, `ListRow`.
- `components/data-grid.tsx`: `DataGrid` (sticky header, density toggle, numeric columns with units, `lines={2}`,
  j/k/arrows + Enter, column visibility, shaped loading rows after 200 ms, empty row; choices in `ket:grid:<id>`;
  `rowActions(row)` gives the row's `ActionList`, `rowActionsLabel(row)` names its "…", `canOpen(row)` says which rows `onOpen` opens, `rowId(row)` is what Copy ID
  copies when the row key is not a Ket id; a page action with the id `open`, `new-tab`, `copy-link` or `copy-id` takes
  the built-in one's place),
  `Truncate`, `TwoLine`.
- `components/status-badge.tsx`: `StatusBadge` (dot + label, tone from the status or `tone`).
- `components/error-fix.tsx`: `ErrorFix`, `FixSteps` (message, cause, fix); `lib/errors.ts` `explainError`.
- `components/states.tsx`: `useDelayed` / `Delayed`, `PageSkeleton`, `TableSkeleton`, `KpiStripSkeleton`,
  `ChartSkeleton`, `ChartPanelSkeleton`, `ListSkeleton`, `EmptyState` (`first-run` | `no-results` | `error`), `QueryError` (Retry, Copy
  details; pass `className=""` inside a widget), `NoAccess`, `NotFound`.
- `components/kpi.tsx`: `KpiStrip`, `KpiCard` (icon, value, delta pill vs previous period, fluid sparkline,
  selectable, `actions`), `Delta`; `charts/sparkline.tsx` `Sparkline` (`fill`, `fluid`).
- `components/filter-bar.tsx`: `FilterBar` (URL chips, Add filter, Clear all; the search box goes first), `ToggleChip`
  (an on/off filter such as Replayable or All logs, `aria-pressed`), `LiveButton` (streaming, pulse dot), `useUrlFilter`, `useUrlSearch`,
  `TimeRangePicker` / `useRange` / `rangeBounds` (window, previous window, bucket interval).
- `components/charts/chart-frame.tsx`: `ChartFrame` (title, view as table, CSV, timezone, summary); `TimeSeries`
  draws horizontal gridlines only and the previous period dashed (`compare`); `palette.ts` is the fixed order.
  `options.ts` builds the ECharts options (bar grouped/stacked/horizontal, categorical line/area, pie/donut, scatter,
  treemap, gauge) that `echart.tsx` `EChart` draws in a lazy chunk; `heat-grid.tsx` `HeatGrid` is the table heatmap
  and the weekday × hour grid; `components/sql/sql-chart.tsx` `SqlChart` + `ChartControls` pick among all of them
  for a SQL result (one 28px control row; options in a popover).
- `components/ui/sheet.tsx`: `Sheet` / `SheetPopup` (`side`, `size`) and `SheetHeader` (`onPrev`/`onNext`) for drawers;
  `components/ui/dialog.tsx` `DialogPopup size`; `components/ui/tabs.tsx` underline `TabsList` (`variant="segmented"`
  for view modes);
  `lib/toast.ts` `toast.undo(title, onUndo)` for reversible actions.
- `components/ui/json-inspector.tsx`: `JsonInspector`, `JsonText`, `JsonLeaf`, `jsonPath`,
  `parseJsonish`; `components/ui/disclosure.tsx`: `Disclosure`.
- `components/ui/action-menu.tsx`: `ActionList` / `MenuAction`, `ContextMenu` (`actions`: a list, or a function of what
  was clicked, so one wraps a whole table or nav; `render` keeps the element it is on), `ActionMenu` (the "…", nothing
  when the list is empty), `ActionItems` + `useActionRunner` (the same items inside another popup), `copyAction`,
  `linkActions`, `linkUnder`, `CardActions`; `charts/point-menu.tsx`: `PointMenu`, `pointIndex`.
- `components/ui/confirm-dialog.tsx`: `ConfirmDialog` (`typed`; a returned promise keeps it open and busy);
  `components/ui/copy-value.tsx`: `CopyValue`, `CopyButton` (the icon springs to a check);
  `components/ui/code-block.tsx`: `CodeBlock` (a snippet with a copy button and a context menu);
  `components/ui/number-roll.tsx`: `NumberRoll`; `components/ui/segmented-control.tsx`: `SlidingIndicator` (the thumb
  under the active item of any row of choices).
- `components/ui/tooltip.tsx`: `Tip` (label + shortcut), `ChromeTips`, `TIP_DELAY`; `components/ui/picker.tsx`:
  `Picker`, `pickerOrder`; `lib/actions.ts`: `ACTIONS`, `shortcutText`, `keysOf`, `ariaKeys`, `actionForKey`;
  `lib/utils.ts`: `popupMotion` (any popup around its trigger), `popIn` (an icon or chip that appears).
- Shell (`components/shell/app-shell.tsx`, `sidebar.tsx`): the sidebar per "Sidebar" above, top bar with the
  breadcrumb; `<TopBarActions>` portals page actions into the top bar; `NavGroup` (collapsible, `id`,
  `defaultOpen`, `active`) / `NavLink` (`current`, `count`, `pin`) for custom sidebars; `lib/sidebar.ts`
  holds the stored section and pin state.

## Screenshot harness

`e2e/shots.spec.ts` renders every route of `e2e/shots.manifest.ts` (route, area, mocked Ops by name, optional
`storage` such as a theme, optional `play` steps that open a menu, tooltip or picker before the shot) against the built SPA with the mocked API, light and dark, 1280, 1024 and 768 wide, into
`e2e/shots/<area>/<name>-<theme>-<width>.png` (gitignored). After writing the PNG a shot **fails** when the page or
`<main>` scrolls sideways, when it shows the error of an Op without a fixture, or when a box with `overflow: hidden|clip` clips its content (ellipsis and scroll panes are
fine). `PORT=<n>` runs the harness's server on another port, so worktrees can shoot in parallel. Add your routes and
their fixtures to the manifest, then:

```sh
mise x -- pnpm --filter web build                    # the harness serves dist/
mise x -- pnpm --filter web shots                    # every area
mise x -- pnpm --filter web shots --grep @flags      # one area (the tag is the manifest's `area`)
```

Open the PNGs with the Read tool and fix what looks wrong before finishing.

`e2e/shift.spec.ts` loads every route of the same manifest at 390 and 1440 wide with each answer and font held back, and
sums what the browser's Layout Instability API saw move: on a first visit at most 0.025 at 1440 (a few named routes more)
and 0.09 at 390, on the second one 0.01. A few routes also run with every animation on. A
failure lists each moved element with its rectangles before and after.

```sh
mise x -- pnpm --filter web shift                    # every route
mise x -- pnpm --filter web shift --grep @flags      # one area
```

## Process for every page you touch

1. Use the shared building blocks (`Page`, `PageHeader`, table, `StatusBadge`, states, chart frame, `FilterBar`); add
   to them instead of styling one page.
2. Apply the checklist below, then run the screenshot harness (`apps/web/e2e/shots.spec.ts`, mocked API, light and
   dark, 1280, 1024 and 768 wide) for your routes and LOOK at the PNGs (open them with the Read tool) before you finish:
   fix what looks wrong, cramped, unaligned or unfinished.
3. Try worst-case data (`break-ui` skill): long names, 0 items, huge counts, nulls, non-Latin text.

## Checklist

1. One title, at most one accent primary action; the rest secondary or ghost.
2. Squint test: title, primary metric and primary action stand out; nothing else competes.
3. Spacing only from the scale; between-group gap ≥ 2× within-group gap.
4. Type only from the scale; de-emphasize with color/size, not thin weights.
5. Numbers tabular (numeric content only), right-aligned in tables, consistent decimals, abbreviated with the exact
   value on hover.
6. Contrast targets met in light and dark.
7. One accent; semantic colors paired with icon or text.
8. Cards: border, no shadow (none anywhere), no nesting; icons per the icon table, never dimmed with opacity.
9. Tables per the table rules above.
10. Empty, no-results and error states with an action; no empty flash while loading.
11. Skeletons shaped like the result; stale data kept during refetch.
12. Per-widget errors with Retry, each with its cause and its fix.
13. Charts per the chart rules above.
14. Filters as URL-synced chips with Clear all.
15. Forms per the form rules above.
16. Destructive actions ask, and the question names what is lost.
17. Hover, `:focus-visible` ring (2px, offset 2; inset in tables, lists, menus, sidebar), active and disabled (with
    reason) on every interactive element.
18. Controls on the height ladder, radii from the scale, hit areas ≥ 24 (44 touch).
19. A context menu on every object the page shows, its list also behind a "…"; most used action first.
20. Full keyboard path: Tab order, arrows/j-k in lists, Esc closes the top layer, Cmd+K reaches the page's actions,
    shortcuts shown in tooltips.
21. Motion rules above: every state change springs, nothing shifts (`pnpm --filter web shift --grep @<area>`), a second
    click mid-way turns it around.
22. Optimistic updates with rollback for toggles and renames.
23. Holds at 1280/1024/768; no horizontal page scroll at 375.
24. Worst-case data tried.
25. Relative times in lists, absolute on hover; timezone on charts.
26. Light and dark screenshots looked at before finishing.
