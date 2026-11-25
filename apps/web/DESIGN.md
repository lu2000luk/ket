# Ket dashboard design guide

Binding for every dashboard change (Milestone F redesign, owner 2026-11-24: full redesign, Linear/Vercel-like look,
screenshot reviews). Sources: the F research in Ket's planning notes (craft rules from Refactoring UI, Geist, Carbon,
NN/G, GOV.UK, WCAG 2.2; patterns from Linear, Vercel, Sentry, PostHog, Plausible, Raycast, Langfuse/Helicone) and the
house skills in `.claude/skills` (read `emil-design-eng` first; `break-ui` for worst-case data).

## Direction

Calm, dense, fast, keyboard-first. Neutral greys with one accent; structure from hairline borders and tone, not
shadows or color. Content is the brightest surface; chrome (sidebar, top bar, toolbars) is one step dimmer. Every
screen answers "what matters here" in one glance: one title, one primary action, one primary metric or list.

## Tokens (defined once in `src/styles.css`, used everywhere; no ad-hoc values in pages)

- **Spacing:** 4px grid. Within a group 8 (`gap-2`), between groups 16–24 (`gap-4`/`gap-6`), between sections 32
  (`gap-8`). Page padding 24 (16 below `lg`). The gap between groups is at least 2× the gap inside them.
- **Type:** page title 20/28 600, section title 14/20 600, body 13/20 400, meta 12/16 400 muted, micro 11/14 500
  (badges, kbd, table header), KPI value 28/32 600, mono 12/18 for ids, keys, hashes, stack traces. Weights 400/500/600
  only. At most 3 sizes per view. `tabular-nums` on every number. One sans (Inter or Geist, via the existing font
  setup) plus one mono; never the whole UI in mono.
- **Color:** a 10-step neutral ramp with roles (100–300 backgrounds, 400–600 borders, 700–800 solids, 900 secondary
  text, 1000 primary text), one accent, semantic success/warning/danger/info used only for status and always paired
  with an icon or text. Environment kind keeps its accent bar/pill. Text ≥ 4.5:1, large text, icons, control borders,
  focus rings and chart marks ≥ 3:1, in light and dark. No pure #000/#fff surfaces. Dark mode is first-class, same
  hierarchy (sidebar dimmer than content), borders visible (≈ white/10–14 %).
- **Borders and elevation:** 1px hairline borders on cards, tables, toolbars; no card shadows, no card in card.
  Shadow only for floating layers (popover, menu, dialog, toast), plus a 1px ring in dark mode.
- **Radii:** 4 (badges, kbd), 6 (controls, buttons, inputs), 8 (cards, panels), 12 (dialogs, sheets), full (avatars,
  pills).
- **Control heights:** 24 (xs), 28 (sm), 32 (default), 36 (lg); 44 hit area on touch. Table rows 36 default / 28
  compact (`--row-h`), table header 32, top bar 48, sidebar item 28–32, sidebar 224 expanded / 56 rail.
- **Icons:** one line-icon set, 16 in controls and nav, 14 inline in dense text; monochrome, no colored icon tiles.
- **Motion:** `--ease-out: cubic-bezier(.23,1,.32,1)`. Hover/press 120ms, popover/menu/drawer 160–200ms (scale from
  .96 + fade, origin at the trigger), dialog ≤ 250ms. Only `transform`/`opacity`, never `transition: all`. No motion
  on keyboard actions, the command palette, tables or live data. Press: `scale(.97)`. Respect reduced motion.

## Layout

- **Shell:** sidebar (rules below), top bar 48 with breadcrumb (Org / Project / Env / Page), page actions and the
  "pin this page" button on the right, Cmd+K everywhere. Responsive: holds at 1280, 1024 and 768; the sidebar becomes
  a drawer below `md`; no horizontal page scroll at 375 (tables scroll inside their container).
- **Sidebar** (Linear/PostHog-like; `components/shell/sidebar.tsx`, nav data in `lib/nav.ts`):
  - *Surface:* one tone dimmer than content (`bg-sidebar`), a hairline right border, no other dividers (none between
    items, header or footer); grouping comes from spacing on the 4px scale.
  - *Top:* the org/project switcher (org initial tile, project name, org name as meta, chevron) opens a searchable
    list of every org's projects; the env is a small pill with its colored dot; a Search button showing `⌘/Ctrl K`;
    a `+` quick-create menu (new insight, SQL query, scratchpad, run an Op).
  - *Nav:* Overview, then **Pinned** (only when something is pinned), then the sections of `lib/nav.ts`. Section
    headers are sentence case, 12px medium, muted, with a small chevron; a click (or ArrowRight/ArrowLeft on the
    header) collapses/expands. The state is stored per member (`ket:nav:sections:<member>`, every storage access in
    try/catch); sections may start collapsed (`defaultOpen`), but the section holding the current page always opens.
  - *Items:* 16px monochrome line icon + label, 28px rows, quiet hover (`sidebar-accent/60`), active = filled neutral
    background + medium weight + full-strength text (no accent bar, no colored icons), optional right-aligned count
    (`NavLink count`). One nested level at most (`children`), indented to the label, no icon, no guide lines. The
    current item is the longest matching path, so a nested item is current without its parent.
  - *Pins:* a hover pin button on every item and the top bar's pin button for any page (saved insight, flag, …);
    pins are stored per member and project as paths below the env (`ket:nav:pins:<member>:<project>`), so they follow
    an env switch.
  - *Bottom:* Help and docs menu (documentation, keyboard shortcuts, what's new, version, source code for AGPL §13),
    the member row (avatar, name; menu with account, shortcuts, theme, sign out), a light/dark toggle and the rail
    toggle.
  - *Rail:* `[` or the footer button collapses to a 56px icon rail (`ket:panel:sidebar`); items keep their names as
    accessible labels and show tooltips on the right (with their `G` shortcut); each section becomes one icon that
    opens a flyout menu of its items. Below `md` the full sidebar is a left drawer.
  - *Keyboard:* Tab reaches every row; ArrowUp/ArrowDown/Home/End move between visible rows (collapsed rows are
    skipped), Enter opens; `:focus-visible` rings are inset in the sidebar (rows are full-bleed).
  - *Motion:* section collapse animates grid rows + opacity in 180ms `ease-out` (the one sanctioned layout transition:
    a small subtree), chevron rotation 120ms; no motion on keyboard toggles or with reduced motion.
  - *Data:* the env nav comes only from `lib/nav.ts` (sections, items, perms, `g` keys, children); area pages add
    their item there and the layout, rail, palette, shortcut sheet and breadcrumb follow. Org and account pages
    pass their own `NavGroup`/`NavLink` children.
- **Page contract:** every route renders `<Page>` with `<PageHeader title description? actions? tabs?>` and then
  sections. Content max width 1200 for reading pages (settings, forms ≤ 640); data pages (tables, charts, editors) use
  the full width.
- **Lists → detail:** row click opens a right-hand drawer for quick look; entities also have a full page (Sentry-like:
  main column + 320px sidebar of facts). Inline edit for single values, a sheet for entities with > 3 fields, a modal
  only for short confirmations.
- **Overview pages** lead with a KPI strip (each KPI: label, value, delta vs previous period, sparkline); clicking a
  KPI drives one large chart; then compact "top" lists and recent activity.

## Components

- **Tables:** sticky header, 36px rows with a density toggle, hover highlight, keyboard row focus (j/k, Enter opens),
  first column a readable name, numbers right-aligned with tabular figures and units in the header, truncation with a
  tooltip (never truncate numbers), relative times with the absolute time on hover, column visibility, empty and
  loading rows.
- **Charts:** horizontal gridlines only, faint; ≤ 6 series from the fixed palette order (same in light and dark);
  direct labels or a top-left legend; tooltip snaps to x and shows every series; previous period as a dashed line;
  timezone stated; "view as table"/CSV; no decorative animation.
- **Filters:** chips, URL-synced, visible active state, "Clear all"; the time-range picker sits top right.
- **Forms and settings:** single column ≤ 640, labels above, one-line hints, "(optional)" instead of asterisks,
  validate on blur with specific messages, sections with a title and description on the left or above, save bar for
  multi-field forms, optimistic toggles with rollback.
- **States:** loading shows nothing under ~200ms, then a skeleton shaped like the final layout; stale data stays
  visible while refetching. Empty states explain the area and give one action (a button or a code snippet), distinct
  for first-run, no-results and error. Errors are per widget with Retry and copyable details. Destructive actions:
  Undo toast if reversible, typed-name confirmation only if irreversible.
- **Status:** one `StatusBadge` (dot + label) for all statuses; never color alone.
- **Code and logs:** Monaco themed to the tokens (both modes); logs and stack traces in mono 12 with line numbers,
  level colors, sticky filters.
- **Agent panel:** right-hand panel; proposals shown as diffs or Op previews with Approve/Reject, a visible run
  timeline, undo for applied actions.

## Building blocks (as built, Milestone F)

Tokens live in `src/styles.css` and come out as utilities: type `text-title` / `text-section` / `text-body` /
`text-meta` / `text-micro` / `text-kpi` / `text-mono` (`text-sm` is the 13/20 body size too); ramp `bg-gray-100` …
`text-gray-1000`; accent `bg-brand`, `text-brand-text`, `bg-brand-subtle`; semantic `success` / `warning` /
`destructive` / `info` (`-foreground` for text); radii `rounded-sm` 4, `rounded-lg` 6 (controls), `rounded-xl` 8
(cards, panels, popovers), `rounded-3xl` 12 (dialogs, sheets); `shadow-float` / `shadow-dialog` for floating layers
only; `ease-out` is `--ease-out`, durations `--duration-fast` 120, `--duration-popover` 180, `--duration-dialog` 220;
control heights `--control-xs…lg`, `--row-h`, `--topbar-h`, `--sidebar-w`, `--sidebar-rail`. The coss role variables
(`--background`, `--border`, `--muted-foreground`, `--primary` = brand…) map onto the ramp, so house components follow.
The contrast targets are checked per token in the comments above `:root` and `.dark`.

- `components/page.tsx`: `Page` (`width="full" | "reading" | "form"`), `PageHeader` (title, description, actions,
  tabs, breadcrumb, meta), `PageTabs`, `Breadcrumb`, `Section`, `SectionHeader`, `Panel` (the one card surface).
- `components/data-grid.tsx`: `DataGrid` (sticky header, density toggle, numeric columns with units, j/k/arrows +
  Enter, column visibility, shaped loading rows after 200 ms, empty row; choices in `ket:grid:<id>`).
- `components/status-badge.tsx`: `StatusBadge` (dot + label, tone from the status or `tone`).
- `components/states.tsx`: `useDelayed` / `Delayed`, `PageSkeleton`, `TableSkeleton`, `KpiStripSkeleton`,
  `ChartSkeleton`, `ListSkeleton`, `EmptyState` (`first-run` | `no-results` | `error`), `QueryError` (Retry, Copy
  details; pass `className=""` inside a widget), `NoAccess`, `NotFound`.
- `components/kpi.tsx`: `KpiStrip`, `KpiCard` (value, delta vs previous period, sparkline, selectable), `Delta`.
- `components/filter-bar.tsx`: `FilterBar` (URL chips, Add filter, Clear all), `useUrlFilter`, `useUrlSearch`,
  `TimeRangePicker` / `useRange` / `rangeBounds` (window, previous window, bucket interval).
- `components/charts/chart-frame.tsx`: `ChartFrame` (title, view as table, CSV, timezone, summary); `TimeSeries`
  draws horizontal gridlines only and the previous period dashed (`compare`); `palette.ts` is the fixed order.
- `components/ui/sheet.tsx`: `Sheet` / `SheetPopup` (`side="right" | "left" | "bottom"`) for drawers and sheets;
  `lib/toast.ts` `toast.undo(title, onUndo)` for reversible actions.
- Shell (`components/shell/app-shell.tsx`, `sidebar.tsx`): the sidebar per "Sidebar" above, top bar with the
  breadcrumb; `<TopBarActions>` portals page actions into the top bar; `NavGroup` (collapsible, `id`,
  `defaultOpen`, `active`) / `NavLink` (`current`, `nested`, `count`, `pin`) for custom sidebars; `lib/sidebar.ts`
  holds the stored section and pin state.

## Screenshot harness

`e2e/shots.spec.ts` renders every route of `e2e/shots.manifest.ts` (route, area, mocked Ops by name) against the
built SPA with the mocked API, light and dark, 1280 and 768 wide, into `e2e/shots/<area>/<name>-<theme>-<width>.png`
(gitignored). Add your routes and their fixtures to the manifest, then:

```sh
mise x -- pnpm --filter web build                    # the harness serves dist/
mise x -- pnpm --filter web shots                    # every area
mise x -- pnpm --filter web shots --grep @flags      # one area (the tag is the manifest's `area`)
```

Open the PNGs with the Read tool and fix what looks wrong before finishing.

## Process for every page you touch

1. Use the shared building blocks (`Page`, `PageHeader`, table, `StatusBadge`, states, chart frame, `FilterBar`); add
   to them instead of styling one page.
2. Apply the checklist below, then run the screenshot harness (`apps/web/e2e/shots.spec.ts`, mocked API, light and
   dark, 1280 and 768 wide) for your routes and LOOK at the PNGs (open them with the Read tool) before you finish:
   fix what looks wrong, cramped, unaligned or unfinished.
3. Try worst-case data (`break-ui` skill): long names, 0 items, huge counts, nulls, non-Latin text.

## Checklist

1. One title, at most one accent primary action; the rest secondary or ghost.
2. Squint test: title, primary metric and primary action stand out; nothing else competes.
3. Spacing only from the scale; between-group gap ≥ 2× within-group gap.
4. Type only from the scale; de-emphasize with color/size, not thin weights.
5. Numbers tabular, right-aligned in tables, consistent decimals, abbreviated with the exact value on hover.
6. Contrast targets met in light and dark.
7. One accent; semantic colors paired with icon or text.
8. Cards: border, no shadow, no nesting.
9. Tables per the table rules above.
10. Empty, no-results and error states with an action; no empty flash while loading.
11. Skeletons shaped like the result; stale data kept during refetch.
12. Per-widget errors with Retry.
13. Charts per the chart rules above.
14. Filters as URL-synced chips with Clear all.
15. Forms per the form rules above.
16. Destructive actions per the rules above.
17. Hover, `:focus-visible` ring (2px, offset 2), active and disabled (with reason) on every interactive element.
18. Controls on the height ladder, radii from the scale, hit areas ≥ 24 (44 touch).
19. Full keyboard path: Tab order, arrows/j-k in lists, Esc closes the top layer, Cmd+K reaches the page's actions,
    shortcuts shown in tooltips.
20. Motion rules above.
21. Optimistic updates with rollback for toggles and renames.
22. Holds at 1280/1024/768; no horizontal page scroll at 375.
23. Worst-case data tried.
24. Relative times in lists, absolute on hover; timezone on charts.
25. Light and dark screenshots looked at before finishing.
