// The Cloudflare Pages Function (30 §12.1): `_routes.json` sends it only `mcp`, `api/search` and `search`; every page
// is a static file. Build first: `DOCS_TARGET=cloudflare pnpm --filter @ket/docs build`; wrangler bundles this file
// with the server build on `wrangler pages deploy build/client` (or `pages dev`) from apps/docs.
import { createPagesFunctionHandler } from "@react-router/cloudflare";
import { RouterContextProvider } from "react-router";
import * as build from "../build/server/index.js";

const handler = createPagesFunctionHandler({
  build,
  getLoadContext: () => new RouterContextProvider(),
});

type Context = Parameters<typeof handler>[0] & { env: { ASSETS: unknown } };

export const onRequest = (context: Context) => {
  // Workers have no files: the server reads `.data` from the `<base>/_data/` copy (app/content/store.server.ts)
  (globalThis as Record<string, unknown>).__KET_DOCS_ASSETS__ = context.env.ASSETS;
  return handler(context);
};
