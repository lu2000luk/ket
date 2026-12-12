# Docs on your instance

Every Ket server bundles the docs of its own version and serves them at `/docs` on its public URL, with no sign-in.

## Raw markdown (default)

| Path | Answer |
|---|---|
| `/docs/<path>.md` | the page as `text/markdown; charset=utf-8` |
| `/docs/<path>` | `301` to `/docs/<path>.md`; a folder (and `/docs`) goes to its `README.md` |
| `/llms.txt`, `/docs/llms.txt` | the [llms.txt](https://llmstxt.org) index of the bundled docs |
| `/llms-full.txt`, `/docs/llms-full.txt` | every guide in one file (the generated API and MCP references are left out) |
| `/docs/<section>/llms-full.txt` | one top folder, e.g. `/docs/guides/llms-full.txt` |

Answers carry an `ETag` (`If-None-Match` gets `304`) and `Cache-Control: public, max-age=300`. The dashboard help
sheet, error `type` links and coding agents read these URLs.

## The docs site next to Ket

Set `KET_DOCS_UPSTREAM` to the URL of a `ket-docs` container (for example `http://ket-docs:3000`) and Ket streams
`/docs` and everything below it to that container, so the rendered site lives on the same hostname as the dashboard.

- `GET` and `HEAD` are forwarded, plus `POST /docs/mcp` (the site's docs MCP). Other methods answer `405`.
- `Cookie` and `Authorization` never reach the container, and it cannot set cookies on Ket's hostname. Ket adds
  `X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host` and the request's `X-Request-Id`.
- Request bodies are at most 1 MB (`413`). Pages time out after 10 seconds, `/docs/mcp` after 30.
- When the container is down, times out or answers a 5xx, `.md` paths and the `llms` files fall back to the bundled
  copy (the answer carries `X-Ket-Docs-Fallback: bundled`); other pages answer `502 upstream_error` with the `.md`
  twin in `details.markdown`.
- `/llms.txt` and `/llms-full.txt` at the root always come from the bundled docs.

## The agent's docs

The agent and the docs tools (`docs.search`, `docs.read`, `docs.sections`, `docs.script_api`; in MCP `docs_search`
and the rest) read one of three sources:

| Source | What | When |
|---|---|---|
| Bundled | the docs inside the Ket image, of this server's release line | default; works offline |
| Refreshed bundle | the docs of the same release line downloaded from a docs site | after `docs.refresh` |
| Docs MCP | the docs MCP of the docs container, the public docs site or any URL | `KET_DOCS_MCP` is set |

Each tool takes `source`: `auto` (default) asks the docs MCP when one is set and healthy and reads the local docs
otherwise or when the MCP fails; `local` and `remote` pick one. `version` (`x.y`) asks the docs MCP for another
release line. Every answer says which `source` and `version` it came from, and links the docs site page (`url`)
when the site is reachable. Callers without a token (public docs) always get the local docs. The agent treats docs
MCP answers as untrusted data.

### Settings

Instance settings (`instance_settings.update`, or Instance → Docs in the dashboard), each overridden by its
environment variable:

| Setting | Default | Meaning |
|---|---|---|
| `KET_DOCS_MCP` | unset | `instance` (`<KET_DOCS_UPSTREAM>/docs/mcp`), `public` (`<KET_DOCS_PUBLIC_URL>/mcp`) or an `http(s)://` URL; another Ket's `/mcp?profile=docs` with public docs on works too |
| `KET_DOCS_PUBLIC_URL` | unset | the public docs site: a docs MCP choice, page links, bundle source |
| `KET_DOCS_AUTO_REFRESH` | `off` | `daily` or `weekly`: refresh the local docs at 04:29 UTC |
| `KET_DOCS_BUNDLE_URL` | derived | the folder holding `index.json`; default `<KET_DOCS_UPSTREAM>/docs/bundles`, else `<KET_DOCS_PUBLIC_URL>/bundles` |

`docs.mcp_test` tries a docs MCP before you set it (`server/discover`, `tools/list`, one search) and `docs.status`
shows every source: the local tree on each node, the docs MCP's last check, latency and error, the docs container's
health and the next auto refresh. Calls to the docs MCP time out after 5 seconds, answers over 256 KB are refused, and
after 3 failures in a row the agent reads the local docs for 60 seconds.

### Refreshing the local docs

A docs site build publishes `bundles/index.json` and `bundles/ket-docs-<x.y>.tar.gz` (switch `DOCS_FEATURE_BUNDLES`).
`docs.refresh` (instance admins) reads the index, takes the entry of this server's release line only (docs must match
the code) and downloads it unless that commit is already active. The tarball must match the index's size and sha256
and hold only `.md`, `.txt` and `.json` files of at most 512 KB, with no links and no paths leaving the tree.
Unless `activate` is `false`, every node then reads the new tree: search, read, sections and the `/docs` routes.

- `docs.bundles_list` lists the downloaded bundles (`downloading`, `ready`, `active`, `failed`, `missing`); the 3
  newest are kept.
- `docs.activate` switches to a bundle, or back to the image's docs with `bundled`; its answer names the previous
  tree. A node that cannot read the bundle keeps the image's docs and reports it in `docs.status`.
- `docs.bundles_delete` removes a bundle that is not active.

Bundles are a download cache: backups leave them out, and a restored instance downloads them again.

### In the dashboard

Instance → **Docs** (instance admins) holds all of it:

- **Agent docs source**: Bundled, This instance's docs site, Public docs site or Custom URL (`KET_DOCS_MCP`). The
  docs container and the public site are offered only when `KET_DOCS_UPSTREAM` or `KET_DOCS_PUBLIC_URL` is set.
  **Test** runs `docs.mcp_test` on the choice before you save it; below it the live status of the docs MCP in use
  (last check, latency, error, paused after failures). When `KET_DOCS_MCP` is set in the environment the choice is
  read-only.
- **Docs site** (when a docs container or a public site is set): the container's health and latency, and **Open**.
- **Bundles**: the image's own docs and the downloaded bundles with version, commit, build time, size and status;
  **Refresh now** (`docs.refresh`), and per row **Activate** (`docs.activate`, `bundled` for the image's docs) and
  **Delete bundle** (`docs.bundles_delete`). A node that could not read the active bundle is listed above the table.
- **Refresh and links**: auto refresh, the public docs site and the bundles URL.

The help menu's **Documentation** opens the docs site when Ket can reach one (`docs_url` of `GET /api/v1/instance`),
else the source repository. When the agent searches or reads the docs, its answer card links the pages it used: the
docs site page when the site is reachable, else the raw page at `/docs/<path>.md`.
