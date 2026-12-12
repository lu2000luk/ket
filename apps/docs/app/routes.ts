import { index, type RouteConfig, route } from "@react-router/dev/routes";

// Every docs page goes through one module by path (30 §4); `_config.js` and `_health` are resource routes. The
// markdown twins (`<path>.md`, `Accept: text/markdown`) are answered by the page route's middleware.
export default [
  route("_health", "routes/health.ts"),
  route("_config.js", "routes/config-js.ts"),
  index("routes/page.tsx", { id: "home" }),
  route("*", "routes/page.tsx", { id: "page" }),
] satisfies RouteConfig;
