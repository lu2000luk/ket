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

Set `KET_DOCS_UPSTREAM` to the `http`/`https` URL of a `ket-docs` container (for example `http://ket-docs:3000`) and Ket streams
`/docs` and everything below it to that container, so the rendered site lives on the same hostname as the dashboard.

- `GET` and `HEAD` are forwarded, plus `POST /docs/mcp` (the site's docs MCP). Other methods answer `405`.
- `Cookie`, `Authorization`, `X-Api-Key`, `X-Goog-Api-Key`, `X-Ket-Key` and `X-Ket-Csrf` never reach the container,
  and it cannot set cookies on Ket's hostname. Paths with a `.` or `..` segment answer `404`. Ket adds
  `X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host` and the request's `X-Request-Id`.
- Request bodies are at most 1 MB (`413`). A container that sends nothing for 10 seconds (30 for `/docs/mcp`) times
  out; a slow but steady answer is never cut.
- When the container is down, times out or answers a 5xx, `.md` paths and the `llms` files fall back to the bundled
  copy (the answer carries `X-Ket-Docs-Fallback: bundled`); other pages answer `502 upstream_error` with the `.md`
  twin in `details.markdown`.
- `/llms.txt` and `/llms-full.txt` at the root always come from the bundled docs.
