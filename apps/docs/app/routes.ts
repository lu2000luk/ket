import { index, type RouteConfig, route } from "@react-router/dev/routes";

// Every docs page goes through one module by path (30 §4); `_config.js` and `_health` are resource routes. The
// markdown twins (`<path>.md`, `Accept: text/markdown`) and the llms files (`llms.txt`, `<folder>/llms-full.txt`)
// are answered by the page route's middleware. The `static` target has no server, so no `api/search`, no no-JS
// search page and no `mcp` (30 §12.1); its dialog reads the index file. Static hosts also get `_404`.
const target = process.env.DOCS_TARGET ?? "docker";
const server = target !== "static";

export default [
  route("_health", "routes/health.ts"),
  route("_config.js", "routes/config-js.ts"),
  route("sitemap.xml", "routes/sitemap.ts"),
  route("robots.txt", "routes/robots.ts"),
  ...(server
    ? [
        route("api/search", "routes/search-api.ts"),
        route("search", "routes/search.tsx"),
        route("mcp", "routes/mcp.ts"),
      ]
    : []),
  // static hosts serve this as their 404.html (adapters/layout.ts)
  ...(target !== "docker" ? [route("_404", "routes/not-found.tsx")] : []),
  index("routes/page.tsx", { id: "home" }),
  route("*", "routes/page.tsx", { id: "page" }),
] satisfies RouteConfig;
