# @ket/docs

The Ket docs site (docs/plan/30-docs-site.md): React Router 8 in framework mode rendering the repo's `docs/`
(without `docs/plan` and `docs/spikes`). Markdown in `docs/` is the only source; nothing here is content.

```sh
pnpm --filter @ket/docs build        # scripts/data.mjs (docs → .data/latest) then react-router build (prerenders every page)
pnpm --filter @ket/docs start        # react-router-serve build/server/index.js (PORT, default 3000)
pnpm --filter @ket/docs test         # content pipeline, try-it mock and runner (Vitest)
pnpm --filter @ket/docs shots        # Playwright screenshots of the built site, light and dark (e2e/shots)
pnpm --filter @ket/docs check:size   # file-size budgets of the build (site and try-it chunks, llms-full.txt ≤ 5 MB)
pnpm --filter @ket/docs check:mock   # every Op's examples through the mock, answers checked against their schemas
pnpm --filter @ket/docs check:mcp    # the MCP TypeScript SDK client against build/server on port 0, both eras
pnpm --filter @ket/docs check:targets [static|cloudflare|netlify|vercel]  # build and check the static-host outputs
```

Try-it panels (30 §8) answer from an in-browser mock in a Web Worker (`app/mock/`), built by `scripts/data.mjs`
from `server/priv/openapi/ket.json` and `docs/reference/data/` into `.data/<version>/mock/`; nothing leaves the page's
origin (the page's `<meta>` CSP is `connect-src 'self'`; the worker takes its CSP from its own response, so the
hosting headers of 30 §12 cover it). Mock keys: `ket_sk_mock`, `ket_sk_mock_other_env`, `ket_pat_mock`.
Scripts and hooks run in a second worker (`app/runner/`, 30 §8.10) with the real script shim and `ket dev`'s bridge
emulator, stopped after 2 s; ```` ```tryit hook=<hook id> ```` puts a runnable script in a guide. Presets with expected
effects: `packages/script-types/examples/tryit.json` and `docs/recipes/<slug>/tryit.json`. The webhook, `bill.toml` and
`.env` panels use `app/tryit/webhook-sig.ts`, `packages/setup-cli` and `docs/reference/data/config.json`.

Build env: `DOCS_BASE` (`/docs`; `/` on a public domain), `DOCS_TARGET` (`docker`; `static`, `cloudflare`, `netlify`, `vercel`: below), `DOCS_REPO_URL`
(links into the repo outside the site, the repository button), `DOCS_REF` (their ref for the checkout, `HEAD`),
`DOCS_PUBLIC_URL` (absolute links in the markdown twins, canonical links, sitemap), `DOCS_VERSIONS`,
`DOCS_NEXT_REF`, `DOCS_VERSION`, `DOCS_REPO_ROOT` (versions below). Runtime env (Docker server and `_config.js`):
`DOCS_FEATURE_<NAME>` switches (`on`/`off`, 30 §12.4), `DOCS_PUBLIC_URL`, `DOCS_EDIT_URL`, `DOCS_PUBLIC` (AI
services can fetch the pages; default off on the `docker` target, on for the others: off, "Open in" copies the page
and asks to paste it, and `robots.txt` disallows all), `DOCS_OPEN_IN` ("Open in" targets: `chatgpt`, `claude`,
`perplexity`, `grok` or `Name=https://…?q=`; default `chatgpt,claude`), `DOCS_MCP_RATE_LIMIT` (MCP requests per
second per client address, default 10, `0` off), `DOCS_MCP_PROXY_HOPS` (trusted proxies in front of the server whose
`X-Forwarded-For` entries name the client, default 1; `0` when the server is reachable directly, so every client
shares one bucket), `DOCS_VERSIONS_URL` (a one-version build, such as the `ket-docs` image, links "All versions" in
the version select to the same page there: the public site), `PORT`.

Docker: `deploy/docker/docs.Dockerfile` builds the `ket-docs` image (30 §12.3) from the repo root; only the manual
`ci` workflow builds it (job `docs-image`). `pnpm --filter @ket/docs check:serve [dir]` runs `react-router-serve`
from a build (or from the image's layout, `pnpm --filter @ket/docs deploy --prod --legacy <dir>` plus `build/` and
`.data/`, as CI does) and checks it without Docker.

Versions (30 §11): one per release line `x.y`, from branch `release/x.y` when it exists, else the newest tag
`vx.y.z`. `DOCS_VERSIONS` picks them, comma-separated: `all-current-major` (default: every minor of the newest
major plus the last minor of each earlier major), `latest`, `all`, `x.y`, `next` (adds `DOCS_NEXT_REF`, default
`master`, at `<base>/next/`), or `checkout` (the working tree only). The newest line is served at `<base>/<path>`,
the others at `<base>/v/<x.y>/<path>`, each with its own search index; a version whose commit is `HEAD` builds from
the working tree, the others from `git archive`. Without release lines, in a shallow clone or without git, the
working tree is the only version (`DOCS_VERSION` names it). `node scripts/versions.mjs` prints the set. Old versions
show a banner and a `rel=canonical` to the latest; the select keeps the path or opens that version's home.

Page footer: "Edit this page" from `DOCS_EDIT_URL` (`https://github.com/<owner>/ket/edit/{ref}/{path}`; generated
pages open their source, such as the Op module, with the command that regenerates them) and the date of the newest
commit touching the page (none on shallow builds). Also `<base>/sitemap.xml` (latest version), `<base>/robots.txt`
(`DOCS_PUBLIC=false`, or unset on the `docker` target, disallows all; absolute URLs use `DOCS_PUBLIC_URL`, else
`X-Forwarded-Proto`/`-Host`, else the request), a 404 page with similar pages, and every version's alias redirects as
`public/_redirects` (Pages, Netlify) and `.data/redirects.json`.

```sh
# the versions e2e against a fixture repository with three release lines
node test/fixtures/versions-repo.ts /tmp/ket-docs-versions
DOCS_REPO_ROOT=/tmp/ket-docs-versions DOCS_VERSIONS=all,next pnpm --filter @ket/docs build
DOCS_FEATURE_LAST_UPDATED=on pnpm --filter @ket/docs exec playwright test -c e2e/playwright.config.ts --project versions
```

Targets (30 §12): `docker` (default) keeps `build/` for `react-router-serve`. The others prerender every page,
move everything below the base so each file sits at its URL path, and turn the prerendered `<base>/_404` into
`404.html`; a function answers only `mcp`, `api/search` and `search`.

| `DOCS_TARGET` | Publish | Function | Host files |
|---|---|---|---|
| `static` | `build/client` | none (no MCP, no no-JS search) | `_redirects` |
| `cloudflare` | `build/client` | `functions/[[path]].ts` (`createPagesFunctionHandler`; reads `.data` from `<base>/_data/` through `ASSETS`), `wrangler.toml` | `_routes.json`, `_headers`, `_redirects` |
| `netlify` | `build/client` | `.netlify/v1/functions/react-router-server.mjs` from `@netlify/vite-plugin-react-router`; `netlify.toml` bundles `.data` | `_headers`, `_redirects` |
| `vercel` | `.vercel/output` (Build Output API v3) | `functions/_ket-docs-api.func`, the server build bundled with `.data` | `config.json` routes and overrides |

`check:targets` builds each target, checks the layout, host files, Build Output config and file limits (Pages:
20 000 files, 100 route rules, 2 000 redirects) and runs each function in Node against the built files. Deploys run
from the manual `docs-deploy.yml` workflow (`wrangler pages deploy`, `netlify deploy --no-build`, `vercel deploy
--prebuilt`; tokens from repo secrets; its `public_url` input is required, since static targets prerender
the sitemap, `robots.txt` and `llms.txt`). Static files get the security headers from the host files, server
responses from the root middleware (`app/security.ts`). Local Pages smoke, by hand (it downloads workerd, so it is not a dependency):

```sh
DOCS_TARGET=cloudflare pnpm --filter @ket/docs build
cd apps/docs && pnpm dlx wrangler@4.168.0 pages dev build/client
```

Page weight: a page is complete HTML and loads one small script, `app/boot.js`. React starts on the first hover, focus,
press or shortcut on a control (`LateScripts` in `app/root.tsx`), so an effect that must run before that belongs in
`boot.js` or CSS, not in a component; so does anything that needs the reader's gesture, such as copying. Large reference pages load the bodies past 80 KB from `_sections/`
(`app/content/sections.ts`). `react-router dev` starts React at once.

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
