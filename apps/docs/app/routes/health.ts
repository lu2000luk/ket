import { getSite } from "../content/store.server.ts";

// Docker HEALTHCHECK (30 §12.3): ok once the built content is readable.
export async function loader() {
  try {
    const site = await getSite();
    return Response.json(
      { status: "ok", version: site.version, pages: Object.keys(site.pages).length },
      { headers: { "cache-control": "no-store" } },
    );
  } catch {
    return Response.json(
      { status: "error" },
      { status: 503, headers: { "cache-control": "no-store" } },
    );
  }
}
