/** The site's base path from `DOCS_BASE` (30 §5.4): `/docs` by default, `/` on a public domain; never a trailing slash. */
export function siteBase(raw: string | undefined): string {
  const b = (raw ?? "/docs").trim().replace(/\/+$/, "");
  if (!b) return "/";
  return b.startsWith("/") ? b : `/${b}`;
}

/** `base` + a site path (`""` is the home page): `/docs/guides/alerts`, `/docs/`, `/guides/alerts`. */
export function sitePath(base: string, path: string): string {
  const root = base === "/" ? "" : base;
  return `${root}/${path}`;
}
