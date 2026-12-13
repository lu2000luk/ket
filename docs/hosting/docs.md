<!-- ket: aliases=guides/self-hosting/docs.md -->
# The docs site and `/docs`

Every Ket server carries the docs of its own version and serves them at `/docs` on its public URL, with no sign-in.
By default that is raw markdown. Add the docs site, the `ket-docs` image, and the same address shows the rendered
site with search, try-it panels and a docs MCP. The site can also run on its own domain on Cloudflare Pages,
Netlify, Vercel or any static host.

```sh
# deploy/compose/.env: run the docs site next to Ket
COMPOSE_PROFILES=docs
KET_DOCS_UPSTREAM=http://ket-docs:3000
```

```sh
docker compose up --build -d --wait
```

Then open `http://localhost:8080/docs/`.

## Three ways to serve the docs

| Setup | `/docs` on your Ket | Good for |
|---|---|---|
| Nothing (default) | raw markdown of the bundled docs | help links, coding agents, offline installs |
| The docs container next to Ket | the rendered site, streamed through Ket | readers on your own install, same hostname |
| A public deploy (Pages, Netlify, Vercel, static, Docker) | unchanged | a docs domain for everyone |

The docs container never gets its own port or hostname: Ket streams `/docs/` to it, so the one-hostname rule holds
and no proxy rule, certificate or DNS name is added. The help sheet in the dashboard keeps reading the same URLs.

## Without the docs site

Ket answers these paths from its bundled docs:

| Path | Answer |
|---|---|
| `/docs/<path>.md` | the page as `text/markdown; charset=utf-8` |
| `/docs/<path>` | `301` to `/docs/<path>.md`; a folder (and `/docs`) goes to its `README.md` |
| `/llms.txt`, `/docs/llms.txt` | the [llms.txt](https://llmstxt.org) index of the bundled docs |
| `/llms-full.txt`, `/docs/llms-full.txt` | every guide in one file (the generated API and MCP references are left out) |
| `/docs/<section>/llms-full.txt` | one top folder, for example `/docs/hosting/llms-full.txt` |

```sh
curl https://ket.example.com/docs/hosting/upgrades.md
curl https://ket.example.com/llms.txt
```

Answers carry an `ETag` (`If-None-Match` gets `304`), `Cache-Control: public, max-age=300` and
`X-Content-Type-Options: nosniff`. The dashboard's help links, error `type` links and coding agents read these URLs.

## The docs site next to Ket

Run the `ket-docs` container on the same Docker network as Ket and set `KET_DOCS_UPSTREAM` on Ket to its address.
The image is `ghcr.io/<owner>/ket-docs` with the same tag as Ket. It listens on port 3000, serves under `/docs`,
runs as a non-root user with a read-only root filesystem, needs no volume and no secret, and reports health on
`/docs/_health`.

### With Docker Compose

The compose file has a `docs` profile. Put both lines in `deploy/compose/.env`:

```sh
COMPOSE_PROFILES=docs
KET_DOCS_UPSTREAM=http://ket-docs:3000
```

Compose cannot set a variable on Ket from an active profile, so the second line is needed too. Then
`docker compose up --build -d --wait` builds and starts `ket-docs` (read-only, a tmpfs `/tmp`, no published port).

Optional `.env` lines for the container:

| Variable | Default | Meaning |
|---|---|---|
| `DOCS_EDIT_URL` | unset | edit links, `https://github.com/<owner>/ket/edit/{ref}/{path}` |
| `DOCS_PUBLIC` | `false` | `true` when AI services can fetch your pages ("Open in" sends the page URL instead of the text) |
| `DOCS_VERSIONS_URL` | unset | a public docs site with every version; the version select links to it |
| `DOCS_MEMORY` | `256m` | the container's memory limit |

The container's `DOCS_PUBLIC_URL` is your `KET_PUBLIC_URL`, so links in markdown twins, canonical links and the
sitemap point at your install.

### With `ket-setup`

`ket-setup` runs the docs container when `bill.toml` has a `[docs]` table. The table is hidden: `ket-setup` never
asks for it, not even with `--expert`, because it adds an image pull nobody asked for. Add it by hand and apply the
bill:

```toml
[docs]
enabled = true
```

```sh
./ket-setup --bill bill.toml
```

Every other key (`image`, `tag`, `container`, `publish_port`, `memory`, `features`, `public_url`, `edit_url`, `versions_url`) is
optional; defaults and meanings are in the [`bill.toml` reference](../reference/bill-toml.md). `edit_url` is a
`https://github.com/<owner>/ket/edit/{ref}/{path}` template; `versions_url` links a site with every version from the
version select (the image holds only its own release line).

What `ket-setup` does with it:

- **Install and `--bill`:** pulls the image with Ket's (same ghcr.io login), creates `<name>-docs` on the install
  network with `--restart unless-stopped`, `--read-only`, a tmpfs `/tmp`, the memory limit, the install label and
  a health check, and gives Ket `KET_DOCS_UPSTREAM=http://<name>-docs:3000`.
- **Reconcile:** the container is compared by its `io.ket.spec` label like every other one and recreated when the
  table changed.
- **`upgrade`:** moves the docs tag with Ket's, unless `tag` is set in the table.
- **`enabled = false` or no table:** stops the container, drops `KET_DOCS_UPSTREAM` from Ket and says so. Only
  `uninstall` removes the container.
- **`status`** lists it with its health, **`uninstall`** removes it with the rest, **`--dry-run`** prints its
  `docker` commands and **`restore`** honours the table.

`KET_DOCS_UPSTREAM` is not in `ket-setup`'s expert list: it is derived from `[docs]`.

### With Kubernetes

```sh
helm upgrade ket deploy/helm/ket -n ket --reuse-values --set docs.enabled=true
```

`docs.enabled=true` adds a Deployment and a Service `<release>-docs`. The Ingress sends `/docs` straight to it, and
the Ket pods get `KET_DOCS_UPSTREAM` pointing at the Service (for the agent's docs and the `.md` fallback).

| Value | Default | Meaning |
|---|---|---|
| `docs.image.repository` | `image.repository` + `-docs` | the docs image |
| `docs.image.tag` | `image.tag`, else the chart's `appVersion` | the docs version |
| `docs.replicas` | `1` | pods |
| `docs.resources` | `limits: { memory: 256Mi }` | resources |
| `docs.publicUrl` | `publicUrl` | `DOCS_PUBLIC_URL` |
| `docs.editUrl` | empty | `DOCS_EDIT_URL` |
| `docs.versionsUrl` | empty | `DOCS_VERSIONS_URL` |
| `docs.features` | `{}` | switches, for example `{ feedback: true, open_in: false }` |

The pods have probes on `/docs/_health` and a read-only root with an `emptyDir` `/tmp`.

### With `docker run`

```sh
docker run -d --name ket-docs --network <ket network> --read-only --tmpfs /tmp \
  -e DOCS_PUBLIC_URL=https://ket.example.com ghcr.io/<owner>/ket-docs:<tag>
```

Then start Ket with `-e KET_DOCS_UPSTREAM=http://ket-docs:3000` on the same network.

### How Ket streams `/docs`

With `KET_DOCS_UPSTREAM` set:

- `GET` and `HEAD` on `/docs` and below are forwarded, plus `POST /docs/mcp` (the site's docs MCP). Other methods
  answer `405`.
- `Cookie`, `Authorization`, `X-Api-Key`, `X-Goog-Api-Key`, `X-Ket-Key` and `X-Ket-Csrf` never reach the container,
  and it cannot set cookies on Ket's hostname. Paths with a `.` or `..` segment answer `404`. Ket adds
  `X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host` and the request's `X-Request-Id`.
- Request bodies are at most 1 MB (`413`). A container that sends nothing for 10 seconds (30 for `/docs/mcp`) times
  out; a slow but steady answer is never cut.
- When the container is down, times out or answers a 5xx, `.md` paths and the `llms` files fall back to the bundled
  copy (the answer carries `X-Ket-Docs-Fallback: bundled`). Other pages answer `502 upstream_error` with the `.md`
  twin in `details.markdown`.
- `/llms.txt` and `/llms-full.txt` at the root always come from the bundled docs.

## Publishing the docs on their own domain

The site in `apps/docs` builds for five targets. They render the same pages and differ in where the dynamic routes
(the docs MCP and the search API) run.

| `DOCS_TARGET` | Publish | Dynamic routes |
|---|---|---|
| `docker` (default) | `build/` for `react-router-serve` | in the Node server |
| `static` | `build/client` on any static host | none: no MCP, no search without JavaScript (the search dialog still works) |
| `cloudflare` | `build/client` on Cloudflare Pages | a Pages Function; `_routes.json` sends only those paths to it |
| `netlify` | `build/client` | a Netlify function |
| `vercel` | `.vercel/output` (Build Output API v3) | one Node.js function |

Build one locally from the repository root:

```sh
DOCS_TARGET=cloudflare DOCS_BASE=/ DOCS_PUBLIC_URL=https://docs.example.com \
  pnpm --filter @ket/docs build
```

`DOCS_BASE` is `/docs` by default (behind Ket); use `/` on a docs domain.

### The deploy workflow

`.github/workflows/docs-deploy.yml` deploys to Cloudflare Pages, Netlify and Vercel. It runs only when started by
hand (**Actions → docs-deploy → Run workflow**). It checks out the full history so every release line becomes a
version, builds and checks each target, then deploys the prebuilt output.

| Input | Default | Meaning |
|---|---|---|
| `targets` | `cloudflare,netlify,vercel` | comma list |
| `base` | `/` | `DOCS_BASE` |
| `public_url` | empty | `DOCS_PUBLIC_URL`: the site's origin |
| `versions` | `all-current-major` | `DOCS_VERSIONS` |
| `deploy` | `true` | `false` builds and checks only |

| Target | Repository secrets | Repository variables |
|---|---|---|
| Cloudflare Pages | `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | `DOCS_CF_PAGES_PROJECT` (default `ket-docs`) |
| Netlify | `NETLIFY_AUTH_TOKEN`, `NETLIFY_SITE_ID` | |
| Vercel | `VERCEL_TOKEN`, `VERCEL_ORG_ID`, `VERCEL_PROJECT_ID` | |

`DOCS_EDIT_URL` is read from a repository variable for every target. A host's own git integration (a build on
every push) also works; it builds only the latest version.

### Versions

A version is a release line `x.y`, taken from the branch `release/x.y` when it exists, else from the newest tag
`vx.y.z`. The newest line is served at `<base>/<path>`, older ones at `<base>/v/<x.y>/<path>`. `DOCS_VERSIONS`
picks the set, comma-separated:

| Value | Builds |
|---|---|
| `all-current-major` (default) | every minor of the newest major, plus the last minor of each earlier major |
| `latest` | the newest line only |
| `all` | every line |
| `x.y` | that line |
| `next` | adds `DOCS_NEXT_REF` (default `master`) at `<base>/next/` |
| `checkout` | the working tree only |

Without release lines, in a shallow clone or without git, the working tree is the only version. The `ket-docs`
image holds its own release line only; set `DOCS_VERSIONS_URL` to send readers to a site with every version.

## Settings of the site

Build settings (read when the site is built):

| Variable | Default | Meaning |
|---|---|---|
| `DOCS_TARGET` | `docker` | `docker`, `static`, `cloudflare`, `netlify`, `vercel` |
| `DOCS_BASE` | `/docs` | the base path; `/` on a docs domain |
| `DOCS_VERSIONS` | `all-current-major` | the versions to build (above) |
| `DOCS_NEXT_REF` | `master` | the ref of the `next` version |
| `DOCS_VERSION` | | the label of a checkout-only build |
| `DOCS_REPO_URL` | | links into the repository outside the site, and the repository button |
| `DOCS_REF` | `HEAD` | the ref those links use |

Runtime settings (read by the Docker server at each request; prerendered into the build on static targets):

| Variable | Default | Meaning |
|---|---|---|
| `DOCS_PUBLIC_URL` | | the site's origin: absolute links in markdown twins, canonical links, sitemap |
| `DOCS_PUBLIC` | `false` in Docker, `true` elsewhere | AI services can fetch the pages; `false` also makes `robots.txt` disallow everything |
| `DOCS_EDIT_URL` | | edit link template with `{ref}` and `{path}`; unset, no edit links |
| `DOCS_VERSIONS_URL` | | a public site with every version, linked from the version select |
| `DOCS_OPEN_IN` | `chatgpt,claude` | "Open in" targets: `chatgpt`, `claude`, `perplexity`, `grok`, or `Name=https://…?q=` |
| `DOCS_MCP_RATE_LIMIT` | `10` | docs MCP requests per second per client address; `0` turns the limit off |
| `PORT` | `3000` | the Docker server's port |

### Feature switches

Each feature has a switch `DOCS_FEATURE_<NAME>` set to `on` or `off`. Switched-off controls are hidden before the
page paints, and the server routes behind them are off.

| Switch | Default | Controls |
|---|---|---|
| `SEARCH` | on | the search dialog, its index and `api/search` |
| `MCP` | on | `<base>/mcp` (never on `static`) |
| `LLMS` | on | `llms.txt` and the `llms-full.txt` files |
| `MARKDOWN` | on | `.md` twins and `Accept: text/markdown` |
| `COPY` | on | the "Copy page" menu |
| `OPEN_IN` | on | the "Open in" AI targets |
| `TRY_IT` | on | every try-it panel |
| `VERSIONS` | on | the version select and other versions' pages |
| `EDIT` | on when `DOCS_EDIT_URL` is set | edit links |
| `LAST_UPDATED` | on | last-updated dates |
| `BUNDLES` | on | `<base>/bundles/`, the docs bundles instances download |
| `FEEDBACK` | off | "Was this helpful?" sent to a Ket instance |
| `ANALYTICS` | off | pageviews sent to a Ket instance |

`VERSIONS` and `BUNDLES` also skip their build work when off.

### What the site answers

| Path | What |
|---|---|
| `<base>/<path>` | a page |
| `<base>/<path>.md`, or `Accept: text/markdown` | its markdown twin (home: `<base>/index.md`) |
| `<base>/llms.txt`, `<base>/llms-full.txt` | the llms index and every prose page in one file |
| `<base>/<tab>/llms-full.txt`, `<base>/reference/api/<tag>/llms-full.txt` | one tab, one API tag |
| `<base>/mcp` | the docs MCP (`POST`, JSON answers, no token) |
| `<base>/api/search?q=&version=&tab=&kind=&limit=` | search as JSON |
| `<base>/search?q=` | the search page that works without JavaScript |
| `<base>/sitemap.xml`, `<base>/robots.txt` | for crawlers |
| `<base>/_config.js` | the feature switches |
| `<base>/_health` | the health check |

Try-it panels run against a mock inside the reader's browser. Nothing they do reaches a Ket instance, including
yours.

## Docs for the agent

The agent and the docs tools (`docs.search`, `docs.read`, `docs.sections`, `docs.script_api`; in MCP
`docs_search` and the rest) read one of three sources:

| Source | What | When |
|---|---|---|
| Bundled | the docs inside the Ket image, of this server's release line | default; works offline |
| Refreshed bundle | the same release line downloaded from a docs site | after `docs.refresh` |
| Docs MCP | the docs container's MCP, the public docs site or any URL | `KET_DOCS_MCP` is set |

A page or folder that moved still answers at its old path: `docs.read` and `docs.sections` follow it to the new one.

`KET_DOCS_UPSTREAM` (above) is read at boot. The other four are instance settings: an env var, or **Instance →
Docs** in the dashboard, where a set env var wins.

| Variable | Default | Meaning |
|---|---|---|
| `KET_DOCS_PUBLIC_URL` | unset | the public docs site: a docs MCP choice, page links, bundle source |
| `KET_DOCS_MCP` | unset | `instance` (`<KET_DOCS_UPSTREAM>/docs/mcp`), `public` (`<KET_DOCS_PUBLIC_URL>/mcp`) or an `http(s)://` URL |
| `KET_DOCS_AUTO_REFRESH` | `off` | `daily` or `weekly` |
| `KET_DOCS_BUNDLE_URL` | derived | the folder with `index.json`: `<KET_DOCS_UPSTREAM>/docs/bundles`, else `<KET_DOCS_PUBLIC_URL>/bundles` |

Each tool takes `source`: `auto` (default) asks the docs MCP when one is set and healthy and reads the local docs
otherwise or when the MCP fails; `local` and `remote` pick one. `version` (`x.y`) asks the docs MCP for another
release line. Every answer says which `source` and `version` it came from, and links the docs site page (`url`)
when the site is reachable. Callers without a token (public docs) always get the local docs. The agent treats docs
MCP answers as untrusted data. Auto refresh runs at 04:29 UTC.

`docs.mcp_test` tries a docs MCP before you set it (`server/discover`, `tools/list`, one search) and `docs.status`
shows every source: the local tree on each node, the docs MCP's last check, latency and error, the docs container's
health and the next auto refresh, with credentials and query strings removed from every URL. Calls to the docs MCP
time out after 5 seconds, answers over 256 KB are refused, and after 3 failures in a row the agent reads the local docs for 60 seconds.

### Refreshing the local docs

A docs site build publishes `bundles/index.json` and `bundles/ket-docs-<x.y>.tar.gz` (switch `DOCS_FEATURE_BUNDLES`).
`docs.refresh` (instance admins) reads the index, takes the entry of this server's release line only (docs must match
the code) and downloads it unless a bundle with that sha256 is already active. The tarball must match the index's
size and sha256 and hold only `.md`, `.txt` and `.json` files of at most 512 KB, with no links and no paths leaving the tree.
Unless `activate` is `false`, every node then reads the new tree: search, read, sections and the `/docs` routes.

- `docs.bundles_list` lists the downloaded bundles (`downloading`, `ready`, `active`, `failed`, `missing`); the 3
  newest usable ones are kept, failed ones go after the next successful refresh, and a download that has not finished
  within an hour is marked `failed`.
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

The help menu's **Documentation** opens the docs site when one is set (`docs_url` of `GET /api/v1/instance`),
else the source repository. When the agent searches or reads the docs, its answer card links the pages it used: the
docs site page when the site is reachable, else the raw page at `/docs/<path>.md`.

The site's docs MCP and an instance's `/mcp?profile=docs` have the same five tools (`docs_search`, `docs_read`,
`docs_sections`, `docs_script_api`, `ops_describe`), so the agent and your MCP clients can use either. Connecting
MCP clients is in [MCP](../admin/mcp.md).

## Troubleshooting

See [Troubleshooting](troubleshooting.md#the-docs-site).
