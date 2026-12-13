import { sitePath } from "../base.ts";
import { originOf } from "../content/locate.server.ts";
import { getSite } from "../content/store.server.ts";

// `<base>/robots.txt` (30 §15): `DOCS_PUBLIC=false` (or unset on the docker target: a site behind an instance) disallows everything; otherwise
// everything is allowed and the sitemap is named.
export async function loader({ request }: { request: Request }) {
  const site = await getSite();
  // shortcut: mirrors d605's readPublic (unset = closed on the docker target); call readPublic once both merge.
  const raw = process.env.DOCS_PUBLIC?.trim() ?? "";
  const closed =
    /^(0|false|off|no)$/i.test(raw) ||
    (!/^(1|true|on|yes)$/i.test(raw) && (process.env.DOCS_TARGET ?? "docker") === "docker");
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
