import { sitePath } from "../base.ts";
import { originOf } from "../content/locate.server.ts";
import { getSite } from "../content/store.server.ts";

// `<base>/robots.txt` (30 §15): `DOCS_PUBLIC=false` (a site behind an instance) disallows everything; otherwise
// everything is allowed and the sitemap is named.
export async function loader({ request }: { request: Request }) {
  const site = await getSite();
  const closed = /^(0|false|off|no)$/i.test(process.env.DOCS_PUBLIC?.trim() ?? "");
  const body = closed
    ? "User-agent: *\nDisallow: /\n"
    : `User-agent: *\nAllow: /\n\nSitemap: ${originOf(request)}${sitePath(site.base, "sitemap.xml")}\n`;
  return new Response(body, {
    headers: {
      "content-type": "text/plain; charset=utf-8",
      "cache-control": "public, max-age=300",
    },
  });
}
