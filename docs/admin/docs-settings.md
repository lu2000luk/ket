# Docs settings

The Ket agent, MCP clients and the docs Ops read these docs to answer questions and write scripts. This page
chooses where they read them from: the copy inside the Ket image, a fresher copy downloaded from a docs site, or
a remote docs MCP server. All of it is set by instance admins.

```sh
# read the docs from the public docs site's MCP, fall back to the bundled copy when it fails
curl -X PATCH https://ket.example.com/api/v1/orgs/<org_id>/admin/settings \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"docs_public_url": "https://docs.example.com", "docs_mcp": "public"}'
```

Serving the docs site itself, next to Ket or on its own domain, is a hosting task: see
[Hosting](../hosting/README.md).

## Three sources

| Source | What | When |
|---|---|---|
| Bundled | the docs inside the Ket image, of this server's release line | the default; works offline |
| Refreshed bundle | the same release line, downloaded from a docs site | after a refresh; replaces the bundled copy as the local docs |
| Docs MCP | the docs MCP of the docs container, of the public docs site, or of any URL | when `KET_DOCS_MCP` is set |

The bundled copy or a refreshed bundle is the **local** docs. A docs MCP is the **remote** source.

## How a docs call picks its source

The docs Ops (`docs.search`, `docs.read`, `docs.sections`, `docs.script_api`; in MCP and for the agent
`docs_search`, `docs_read`, `docs_sections`, `docs_script_api`) take a `source`:

| `source` | Reads |
|---|---|
| `auto` (default) | the docs MCP when one is set and healthy; the local docs otherwise, and when the MCP call fails |
| `local` | the local docs |
| `remote` | the docs MCP only |

- `version` (`x.y`) asks the docs MCP for another release line. The local docs are always this server's.
- Every answer says which `source` and `version` it came from.
- Answers link the page on the docs site (`url`) when a site is reachable: `KET_DOCS_PUBLIC_URL`, or
  `KET_DOCS_UPSTREAM` with `KET_PUBLIC_URL`.
- A docs MCP that answers with its own error, such as `not_found`, has answered: there is no fallback.
- Callers without a token (the public docs profile, `KET_MCP_PUBLIC_DOCS=true`) always read the local docs. Two
  instances pointing at each other therefore cannot loop, and anonymous calls cause no outbound traffic.
- The agent treats docs MCP answers as untrusted data, like any tool result.

## Settings

Four instance settings, each overridden by its environment variable. They are live: a change applies on every
node at once. Change them in **Instance → Docs** (or **Instance admin → Instance settings**) or with `instance_settings.update`, as in
[Instance settings](instance-settings.md#change-a-setting).

| Setting | Variable | Default | Meaning |
|---|---|---|---|
| `docs_mcp` | `KET_DOCS_MCP` | unset (off) | `instance` (`<KET_DOCS_UPSTREAM>/docs/mcp`, the docs container behind Ket), `public` (`<KET_DOCS_PUBLIC_URL>/mcp`) or an `http(s)://` URL |
| `docs_public_url` | `KET_DOCS_PUBLIC_URL` | unset | the public docs site: a docs MCP choice, page links, a bundle source |
| `docs_auto_refresh` | `KET_DOCS_AUTO_REFRESH` | `off` | `daily` or `weekly`: refresh the local docs at 04:29 UTC |
| `docs_bundle_url` | `KET_DOCS_BUNDLE_URL` | derived | the folder holding `index.json`; default `<KET_DOCS_UPSTREAM>/docs/bundles`, else `<KET_DOCS_PUBLIC_URL>/bundles` |

`KET_DOCS_UPSTREAM`, the URL of the docs container, is not a stored setting: it is read from the environment at
boot.

Any docs MCP server with the same tools works, including another Ket's `/mcp?profile=docs`. Ket sends no
credentials to it, so another Ket must have `KET_MCP_PUBLIC_DOCS=true`.

## Test a docs MCP before you use it

`docs.mcp_test` talks to a docs MCP the way the agent will: the protocol handshake (`server/discover`),
`tools/list` and one `docs_search`.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/docs/mcp-test \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"url": "https://docs.example.com/mcp"}'
```

`url` takes the same forms as `KET_DOCS_MCP` (`instance`, `public` or a URL) and defaults to the current setting.
The answer has `ok`, the protocol version, the server's name and version, its tools, the latency and the error.

## Check the status

`docs.status` shows every source at once. Every member may call it.

- **Local docs:** bundled or which bundle, its version, commit and file count, and every node's tree. A node
  that could not read the active bundle stays on the bundled docs and says so here.
- **Docs MCP:** the URL, the last check, latency, version and error, and whether the circuit breaker is open.
- **Docs site:** the health of the docs container behind `/docs` and the public site URL.
- **Auto refresh:** the mode, the bundle source, the last run and the next.

```sh
curl https://ket.example.com/api/v1/orgs/<org_id>/docs/status -H "Authorization: Bearer ket_pat_…"
```

Calls to a docs MCP time out after 5 seconds, and answers over 256 KB are refused. After 3 failures in a row the
breaker opens and `auto` reads the local docs for 60 seconds.

## Refresh the local docs

A docs site build publishes `bundles/index.json` and one tarball per release line. A refresh downloads the
bundle of this server's own release line, so the docs always match the code.

```sh
curl -X POST https://ket.example.com/api/v1/orgs/<org_id>/docs/refresh \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{}'
```

1. Ket reads the index from `source_url`, else `docs_bundle_url`, else the docs container, else the public site.
2. When the index's commit is already active, nothing is downloaded and the answer says `skipped: true`.
3. Otherwise the answer is a new bundle (`dcb_…`) with status `downloading`, and a background job fetches it.
   Poll `docs.bundles_list`.
4. The tarball must match the index's size and SHA-256. Ket accepts at most 64 MB, 256 MB unpacked, and only
   `.md`, `.txt` and `.json` files of at most 512 KB, with no links and no paths leaving the tree.
5. Unless you passed `"activate": false`, every node then switches to the new tree: search, read, sections and
   the `/docs` routes.

With `docs_auto_refresh` set, the same refresh runs on its own: every day at 04:29 UTC, or for `weekly` once 6.5
days have passed since the last fetch.

## Manage bundles

| Op | What |
|---|---|
| `docs.bundles_list` | the downloaded bundles, newest first: version, commit, build time, size, files, source, status |
| `docs.activate` | make a bundle the local docs, or go back to the image's with `"bundle_id": "bundled"` |
| `docs.bundles_delete` | delete a bundle that is not active, with its stored file |

Statuses: `downloading`, `ready`, `active`, `failed` (with its error) and `missing` (the stored file is gone). At
most one bundle is active; none active means the bundled docs are in use. Ket keeps the 3 newest.

`docs.activate` switches this node first. When the node cannot read the bundle, nothing changes. The answer names
the tree that was active before (`previous`): activate it to go back. An MCP client or the agent asks for
confirmation first.

Bundles live in object storage under `docs-bundles/`. They are a download cache: backups leave them out, and a
restored instance downloads them again with the same settings.

## Who can do what

| Op | Needs |
|---|---|
| `docs.search`, `docs.read`, `docs.sections`, `docs.script_api`, `docs.status` | `mcp:connect` (every member) |
| `docs.mcp_test`, `docs.refresh`, `docs.bundles_list`, `docs.activate`, `docs.bundles_delete` | `instance:admin` |

The admin Ops are in the `docs` toolset. The agent does not list them up front; it can still reach them
through `ops_call`, with the usual confirmations. Refresh, activate and delete are audited.
