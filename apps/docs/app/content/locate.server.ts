// Which version and page a request URL names (30 §11.1): `<base>/v/<x.y>/<path>` and `<base>/next/<path>` belong to
// those versions, everything else to the latest.
import { getSite, getVersionSite, getVersions } from "./store.server.ts";
import type { Site } from "./types.ts";
import { splitVersion, type Version } from "./versions.ts";

/** The part of `pathname` below `base`, without the slashes at its ends. */
export const below = (pathname: string, base: string) =>
  (base === "/"
    ? pathname
    : pathname === base
      ? ""
      : pathname.startsWith(`${base}/`)
        ? pathname.slice(base.length)
        : pathname
  ).replace(/^\/+|\/+$/g, "");

export interface Located {
  version: Version;
  versions: Version[];
  site: Site;
  /** the path inside the version, not normalized (may end in `.md`) */
  rest: string;
}

/** `pathname` may be a single-fetch data URL (`/docs/_.data` for the home page, `/docs/guides/x.data`). */
export async function locate(pathname: string): Promise<Located> {
  const url = pathname.replace(/\/_(?:root)?\.data$/, "/").replace(/\.data$/, "");
  const served = await getSite();
  const versions = await getVersions();
  const { version, path } = splitVersion(below(url, served.base), versions);
  const site = (await getVersionSite(version.key)) ?? served;
  return { version, versions, site, rest: path };
}

/** The origin of absolute URLs: `DOCS_PUBLIC_URL`, else the proxy's `X-Forwarded-Proto`/`-Host` (Ket sets both in
 * front of the docs container), else the request's (static targets prerender, so set it there). */
export function originOf(request: Request): string {
  if (process.env.DOCS_PUBLIC_URL) return process.env.DOCS_PUBLIC_URL.replace(/\/$/, "");
  const url = new URL(request.url);
  const first = (name: string) => request.headers.get(name)?.split(",")[0]?.trim();
  const proto = first("x-forwarded-proto");
  const host = first("x-forwarded-host");
  return `${proto && /^https?$/i.test(proto) ? proto.toLowerCase() : url.protocol.slice(0, -1)}://${host || url.host}`;
}
