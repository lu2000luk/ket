# CSP and SRI on your site

Custom UIs load from your Ket host under `/u/v1/<publishable key>/<sha256>.<ext>`. Every file is named by its
content hash and checked with Subresource Integrity, so a page with a strict Content-Security-Policy can use them
without `unsafe-inline` or `unsafe-eval`.

## What the SDK does

- Before importing a UI it adds `<link rel="modulepreload" integrity="sha384-…" crossorigin="anonymous">` for every
  module of the UI's static graph (the shared runtime chunk, the item's chunks, the entry), then `import()`s the
  entry. The browser's module map uses the verified preloaded modules, so SRI holds for the whole graph.
- CSS and strings are fetched with `fetch(url, {integrity})` and the CSS is adopted as a constructed stylesheet: no
  `<style>` elements, so no `style-src 'unsafe-inline'`.
- A file that fails its SRI check counts as a failed load: the built-in UI shows and `$ui_failed` is sent.

## The nonce

Pass your CSP nonce to the SDK; it goes on the modulepreload links:

```ts nocheck browser SDK fragment (init imported from @ket/js)
const ket = init("ket_pk_…", { host: "https://ket.example.com", ui: true, nonce: document.querySelector("meta[name=csp-nonce]")?.getAttribute("content") ?? undefined });
```

## A policy that works

```
script-src 'self' 'nonce-<nonce>' https://ket.example.com;
connect-src 'self' https://ket.example.com;
img-src 'self' https://ket.example.com data:;
font-src 'self' https://ket.example.com;
frame-src https://ket.example.com;
```

- `script-src` with the Ket host: the UI chunks. `'strict-dynamic'` also works, since the modules are imported by
  the nonce'd SDK.
- `connect-src`: the SDK's API calls, the CSS and strings files.
- `img-src` and `font-src`: only if your UIs have assets.
- `frame-src`: only for items with `"sandbox": "iframe"` (Ket's `frame.html`).

## Serving

`/u/v1/` files need no auth: they are public by design and addressed by hash. Responses carry
`Cache-Control: public, max-age=31536000, immutable`, `Cross-Origin-Resource-Policy: cross-origin` and CORS `*`; a
new version is a new URL, so a CDN or proxy in front of Ket can cache them forever. A hash the env does not use
answers 404, and requests count against the key's flag rate limit. Only a publishable key works in the path.
