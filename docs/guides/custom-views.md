# Custom views

The Overview and the area pages are dashboards you can change: Ket ships a default layout for each, admins change
it for the whole project, every member can keep a personal variant, and anyone can go back to the default. Any
dashboard can also be pinned to the sidebar for everyone, kept private, or made the project's Overview. Templates, variables and live boards are in
[Dashboards](live-dashboards.md).

## Views

A view is a dashboard row with a view key. Its tiles run in the env you are looking at.

| View key | Page | Shape |
|---|---|---|
| `overview` | `/` | page |
| `web` | `/web` (the former page is at `/web/explore`) | page |
| `ai` | `/ai` ("AI overview") | page |
| `ai_spend` | `/ai/spend` (explorer at `/ai/spend/explore`) | page |
| `revenue` | `/revenue` (explorer at `/revenue/explore`) | page |
| `reliability` | band above `/issues` | band |
| `releases` | band above `/releases` | band |
| `feedback` | band above `/feedback` | band |
| `experiments` | band above `/experiments` | band |
| `flags` | band above `/flags` | band |

A **band** is at most two rows of tiles above an area's list. It collapses (remembered per member in the browser)
and keeps the list's URL state. On narrow screens a band shows its first two tiles and "Show all". Members without
`insights:read` see no band.

## Tiles

Views and dashboards take the same tiles:

- `insight`: a saved insight. `stat`: one number. `text`: markdown. `view`: another dashboard.
- `query`: an inline insight spec (any kind, or `{"kind": "sql", …}` checked like a saved SQL insight), so a layout
  needs no saved insights. Its menu has "Save as insight".
- `widget`: a component from the widget catalog (`dashboards.widgets`, REST `GET /api/v1/projects/:project_id/widgets`):
  KPIs (`kpi`, `kpi_strip`), top events, top unresolved issues, release health, recent activity, onboarding
  checklist, the web tables (pages, entry/exit, sources, devices, locations, vitals, goals, live visitors), AI spend
  by alias/model/provider/key/user/app and spend windows, provider health, feedback, experiments, flags and revenue
  movements. Each entry lists the permissions it needs (any one of them shows the tile) and its config (`limit`,
  `by`).
- `action`: a button with a small form that runs a deployed script's job (`dashboards.run_action`, `jobs:write`).
- `lock`: a tile may pin `range` and/or `interval`; otherwise the dashboard's variables apply.

Shipped layouts label tiles with message keys (`{"msg": …}`), so labels follow the viewer's language until someone
edits the text.

## Which layout you see

Your personal variant, else the project's shared layout, else Ket's default. `dashboards.view` (REST
`GET /api/v1/projects/:project_id/views/:view_key`) returns it with `source` (`personal`, `project`, `default`),
`default_version`, `update_available` and `hidden_tiles`; `dashboards.views` lists every view key. A personal
layout shows a quiet "Personal" badge in the header.

## Editing

"Customize" in the page header (from medium width up) switches to edit mode:

- Move tiles by their drag handle, or focus the handle and use the arrow keys.
- Resize with the S / M / L / Full size menu or the resize corner (width in twelfths, height in rows).
- Remove a tile (Undo in the toast); "Add tile" adds a saved insight, a KetQL query (needs `sql:read`), text, a KPI
  or any catalog widget.
- Save with **Save for me** (your personal variant, `insights:read`) or **Save for everyone** (the project's
  layout, `insights:admin`; it also drops your own personal variant so you see what you saved), or Discard.
- The ⋯ menu: **Reset my layout**, **Reset to Ket default** (`insights:admin`), both with Undo; **Save as
  dashboard** (copies the view into a normal dashboard); **Review new default** when Ket ships a newer layout
  (`update_available`): see the added and missing tiles, then "Add new tiles" or "Replace with default" (into a
  personal copy if you are not an admin).

A band refuses a save that would take more than two rows. Two people saving the same layout at once get a
`conflict` for the second save (`expected_updated_at`), as with dashboards. Every save, reset and pin is audited.

## Hidden tiles

Tiles whose data you may not read are left out of every response and counted in `hidden_tiles`, never sent as
empty frames: widgets need their catalog permission, insight tiles `insights:read`, SQL tiles (inline or saved)
also `sql:read` and `pii:read` (scripts pass on `sql:read`). When you save a layout, the tiles you could not see
go back to their places, so nobody deletes what they cannot see. This also applies to normal dashboards.

## Permissions

| Action | Needs |
|---|---|
| See a view, save or reset your own variant | `insights:read` |
| Save or reset the project's layout, pin for everyone, "Use as Overview" | `insights:admin` (owner, admin, project_admin) |
| Create and edit normal dashboards | `insights:write` |

## Sidebar pins, private dashboards and the Overview

- **Pin for everyone** (dashboard ⋯ menu, `insights:admin`) lists a shared dashboard under "Dashboards" in every
  member's sidebar. Over the API: `sidebar: {"pinned": true, "position": 1..999}` on `dashboards.create`/`update`
  (`null` unpins); `dashboards.list` with `pinned: true` returns them in order. Views already have their own nav
  entries and private dashboards cannot be pinned. Personal pins (the pin icon on any page) stay in your browser.
- **Make private** / **Share with the project**: `private: true` on create or update keeps a dashboard to you.
  Other members get `not_found` from every dashboard Op, shares and reports. API keys and scripts cannot own one.
  Making someone else's dashboard private needs `insights:admin`.
- **Use as Overview** (dashboard ⋯ menu, `insights:admin`) copies a dashboard's tiles and variables into the
  project's Overview (`dashboards.view_save` with `from_dashboard_id`).

## Loading

Widget tiles load through one batched call, `dashboards.run` (REST
`POST /api/v1/environments/:env_id/dashboards/:id/run`, `id` a `dsh_` id or a view key). Tiles are asked for as they
come near the viewport; widgets that share an Op call run it once; results not ready within `wait_ms` (default
1.5 s) come back as handles the page polls. With `swr` (the default for views) an expired cached result shows at
once and refreshes in the background. Views opened in the last 7 days are warmed every 15 minutes with their
default variables.

## API

```sh
# the effective Overview layout
curl -H "authorization: Bearer $KET_TOKEN" \
  "$KET_URL/api/v1/projects/$PROJECT/views/overview?include_default=true"

# save a personal variant
curl -X PUT -H "authorization: Bearer $KET_TOKEN" -H 'content-type: application/json' \
  "$KET_URL/api/v1/projects/$PROJECT/views/overview" \
  -d '{"scope": "personal", "tiles": [{"id": "t1", "type": "widget", "widget": "events.top", "config": {"limit": 5}, "w": 6, "h": 3}]}'

# back to the project's layout
curl -X DELETE -H "authorization: Bearer $KET_TOKEN" "$KET_URL/api/v1/projects/$PROJECT/views/overview?scope=personal"
```

MCP tools: `dashboards_views`, `dashboards_view`, `dashboards_view_save`, `dashboards_view_reset`,
`dashboards_widgets`, `dashboards_run`. A personal save needs a member (an OAuth MCP client acts as one; a plain
API key has no member to own it).

Views export like dashboards: see [Exporting](exporting.md).
