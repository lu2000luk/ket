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

## With ket-setup

An install made by [ket-setup](setup-cli.md) runs the site when its `bill.toml` has a `[docs]` table. ket-setup
never asks for it (`--expert` included): add it by hand and run `ket-setup --bill bill.toml` again.

```toml
[docs]
enabled = true
features = { feedback = false }   # DOCS_FEATURE_* switches of the site
```

- The container is `<name>-docs` (image `[image] repo` + `-docs`, Ket's tag), read-only with a tmpfs `/tmp`, no
  volume, no secret and no published port; Ket gets `KET_DOCS_UPSTREAM=http://<name>-docs:3000`.
- `ket-setup upgrade` moves its tag with Ket's. A `tag` in `[docs]` pins it.
- `publish_port = 3100` also publishes it on `127.0.0.1:3100`, for a separate hostname behind your own proxy.
- `edit_url = "https://github.com/<owner>/ket/edit/{ref}/{path}"` adds edit links; `versions_url` links a site with
  every version from the version select (the image holds only its own release line).
- `enabled = false`, or removing the table, stops the container and drops `KET_DOCS_UPSTREAM` from Ket, which then
  serves the bundled markdown again. `ket-setup uninstall` removes the container.
- `status` lists it with its health; `--dry-run` prints its `docker run`; `ket-setup restore --bill` honours it.

Every key: [`[docs]` in the `bill.toml` reference](../../reference/bill-toml.md#docs).
