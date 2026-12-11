import { sitePath } from "../base.ts";
import { originOf } from "../content/locate.server.ts";
import { getSite } from "../content/store.server.ts";

const esc = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

// `<base>/sitemap.xml` (30 §15): every visible page of the latest version, with its last-updated date.
export async function loader({ request }: { request: Request }) {
  const site = await getSite();
  const origin = originOf(request);
  const urls = Object.values(site.pages)
    .filter((p) => !p.hidden)
    .map(
      (p) =>
        `<url><loc>${esc(origin + sitePath(site.base, p.path))}</loc>${p.updated ? `<lastmod>${p.updated.slice(0, 10)}</lastmod>` : ""}</url>`,
    );
  return new Response(
    `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.join("\n")}\n</urlset>\n`,
    {
      headers: {
        "content-type": "application/xml; charset=utf-8",
        "cache-control": "public, max-age=300",
      },
    },
  );
}
