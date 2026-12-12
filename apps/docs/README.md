# @ket/docs

The Ket docs site (docs/plan/30-docs-site.md): React Router 8 in framework mode rendering the repo's `docs/`
(without `docs/plan` and `docs/spikes`). Markdown in `docs/` is the only source; nothing here is content.

```sh
pnpm --filter @ket/docs build        # scripts/data.mjs (docs → .data/latest) then react-router build (prerenders every page)
pnpm --filter @ket/docs start        # react-router-serve build/server/index.js (PORT, default 3000)
pnpm --filter @ket/docs test         # content pipeline (Vitest)
pnpm --filter @ket/docs shots        # Playwright screenshots of the built site, light and dark (e2e/shots)
pnpm --filter @ket/docs check:size   # file-size budgets of the build (llms-full.txt ≤ 5 MB included)
pnpm --filter @ket/docs check:mcp    # the MCP TypeScript SDK client against build/server on port 0, both eras
```

Build env: `DOCS_BASE` (`/docs`; `/` on a public domain), `DOCS_TARGET` (`docker`; `static`), `DOCS_REPO_URL`
(links into the repo outside the site, the repository button), `DOCS_REF` (their ref, `HEAD`), `DOCS_PUBLIC_URL`
(absolute links in the markdown twins). Runtime env (Docker server and `_config.js`): `DOCS_FEATURE_<NAME>`
switches (`on`/`off`, 30 §12.4), `DOCS_PUBLIC_URL`, `DOCS_PUBLIC` (AI services can fetch the pages; default off on
the `docker` target, on for the others: off, "Open in" copies the page and asks to paste it), `DOCS_OPEN_IN` ("Open
in" targets: `chatgpt`, `claude`, `perplexity`, `grok` or `Name=https://…?q=`; default `chatgpt,claude`),
`DOCS_MCP_RATE_LIMIT` (MCP requests per second per client address, default 10, `0` off), `DOCS_MCP_PROXY_HOPS`
(trusted proxies in front of the server whose `X-Forwarded-For` entries name the client, default 1; `0` when the
server is reachable directly, so every client shares one bucket), `PORT`.

Routes: every page at `<base>/<path>`, its markdown twin at `<base>/<path>.md` (home: `<base>/index.md`) and on
`Accept: text/markdown`, `<base>/_config.js` (feature switches, theme before first paint), `<base>/_health`, and
search: `<base>/api/search?q=&version=&tab=&kind=&limit=` (JSON) and `<base>/search?q=` (the page that works without
JavaScript; neither on the `static` target), the docs MCP at `<base>/mcp` (`POST`, stateless Streamable HTTP,
JSON answers; `docs_search`, `docs_read`, `docs_sections`, `docs_script_api`, `ops_describe`, the `ket://docs/*`
resources; not on `static`), and the llms files: `<base>/llms.txt`, `<base>/llms-full.txt` (all prose),
`<base>/<tab>/llms-full.txt` and `<base>/reference/api/<tag>/llms-full.txt` (the Op pages of one tag). Every page has
a "Copy page" button (`c`) with a menu: view and copy the markdown link, open in the AI targets, MCP client configs.
The search dialog (`⌘K`, `/`) loads `<base>/_search/<version>.json`,
the MiniSearch index `scripts/data.mjs` builds next to the pages.

Navigation comes from the README link lists: `docs/README.md` lists the tabs, each tab's README its pages, a link to
a folder's README nests that folder, and pages no README lists are appended to their folder. Optional page metadata
is one comment on the first line: `<!-- ket: aliases=guides/old.md order=3 hidden -->`.
