import { getSite } from "../content/store.server.ts";
import { configScript, readFeatures } from "../features.ts";

// `_config.js` (30 §12.4): the feature switches from the env, rendered per request on the Docker server and
// prerendered from the build env on static targets.
export async function loader() {
  const site = await getSite();
  const body = configScript({
    features: readFeatures(process.env),
    publicUrl: process.env.DOCS_PUBLIC_URL ?? "",
    version: site.version,
  });
  return new Response(body, {
    headers: { "content-type": "text/javascript; charset=utf-8", "cache-control": "no-cache" },
  });
}
