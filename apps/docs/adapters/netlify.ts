// Netlify (30 §12.1): `@netlify/vite-plugin-react-router` (4.0.0, React Router 8 support since that release) writes
// the server function `.netlify/v1/functions/react-router-server.mjs` (`/*`, static files first); this lays out the
// publish directory `build/client` and adds `_headers` and `404.html`. `netlify.toml` bundles `.data` with the
// function.
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { headersFile, publishLayout } from "./layout.ts";

export const NETLIFY_FUNCTION = ".netlify/v1/functions/react-router-server.mjs";

export function writeNetlify(app: string, base: string) {
  if (!existsSync(join(app, NETLIFY_FUNCTION)))
    throw new Error(`adapters: ${NETLIFY_FUNCTION} is missing (is the Netlify Vite plugin on?)`);
  const client = join(app, "build", "client");
  publishLayout(client, base, app);
  writeFileSync(join(client, "_headers"), headersFile(base));
}
