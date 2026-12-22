import { data, redirect } from "react-router";
import { sitePath } from "../base.ts";
import { Article } from "../components/article.tsx";
import { PageActions } from "../components/page-actions.tsx";
import { Shell } from "../components/shell.tsx";
import { locate } from "../content/locate.server.ts";
import { pruneNav } from "../content/nav-prune.ts";
import { runSearch } from "../content/search.ts";
import { editUrl } from "../content/source.ts";
import {
  getLlms,
  getPage,
  getSearch,
  getSite,
  getVersionSite,
  pagePath,
} from "../content/store.server.ts";
import type { Site } from "../content/types.ts";
import { type Version, versionTo } from "../content/versions.ts";
import { readFeatures } from "../features.ts";
import type { Route } from "./+types/page";

const text = (body: string, status: number) =>
  new Response(body, { status, headers: { "content-type": "text/plain; charset=utf-8" } });

// Markdown twins (30 §10.3): `<path>.md` (the home page's is `index.md`), or `Accept: text/markdown` on a page URL,
// in every version. The llms files (30 §10.2): `llms.txt`, `llms-full.txt`, `<tab>/llms-full.txt`,
// `reference/api/<tag>/llms-full.txt`.
const twin: Route.MiddlewareFunction = async ({ request }, next) => {
  const url = new URL(request.url);
  const { version, site, rest } = await locate(url.pathname);
  if (rest === "llms.txt" || rest === "llms-full.txt" || rest.endsWith("/llms-full.txt")) {
    const body = readFeatures(process.env).llms ? await getLlms(rest, version.key) : null;
    if (body === null) return text("Not found\n", 404);
    return new Response(body, {
      headers: {
        "content-type": "text/plain; charset=utf-8",
        "cache-control": "public, max-age=300",
      },
    });
  }
  const accept = request.headers.get("accept") ?? "";
  const isMd = url.pathname.endsWith(".md");
  if (!isMd && !(accept.includes("text/markdown") && !accept.includes("text/html"))) return next();
  if (!readFeatures(process.env).markdown) return text("Not found\n", 404);
  const path = pagePath(isMd ? rest.slice(0, -3) : rest);
  const alias = site.aliases[path];
  if (alias !== undefined) {
    const to = isMd ? sitePath(site.base, `${alias || "index"}.md`) : sitePath(site.base, alias);
    return new Response(null, { status: 301, headers: { location: to } });
  }
  const page = await getPage(path, version.key);
  if (!page) return text("Not found\n", 404);
  return new Response(page.md, {
    headers: {
      "content-type": "text/markdown; charset=utf-8",
      "cache-control": "public, max-age=300",
      vary: "Accept",
    },
  });
};

export const middleware: Route.MiddlewareFunction[] = [twin];

const DATE = new Intl.DateTimeFormat("en", {
  year: "numeric",
  month: "short",
  day: "numeric",
  timeZone: "UTC",
});

/** Where the version select sends each version: the same page when it exists there, else that version's home. */
async function alternates(versions: Version[], path: string) {
  const out = [];
  for (const v of versions) {
    const s = await getVersionSite(v.key);
    if (!s) continue;
    const here = Object.hasOwn(s.pages, path) && !s.pages[path].hidden;
    out.push({
      key: v.key,
      label: v.version,
      latest: v.latest,
      to: versionTo(v.prefix, here ? path : ""),
    });
  }
  return out;
}

/** A one-version build (the ket-docs image holds its own release line, 30 §11.1) with `DOCS_VERSIONS_URL` set: the
 * select offers this version and the same page on the public site with every version. */
function publicSite(version: Version, path: string) {
  const site = process.env.DOCS_VERSIONS_URL?.trim().replace(/\/+$/, "");
  if (!site || !/^https?:\/\//.test(site)) return [];
  return [
    {
      key: version.key,
      label: version.version,
      latest: false,
      to: versionTo(version.prefix, path),
    },
    { key: "", label: "All versions", latest: false, to: `${site}/${path}`, external: true },
  ];
}

/** The 404 page's suggestions: aliases ending like the missing path, then search hits for its last segment's words,
 * then for all its words (30 §15). */
async function suggestions(site: Site, version: Version, path: string) {
  const words = (p: string) => p.split(/[/._-]+/).filter((w) => w.length > 1);
  const out = new Map<string, { to: string; title: string }>();
  const last = path.split("/").pop() ?? "";
  for (const [from, to] of Object.entries(site.aliases))
    if (last && from.split("/").pop() === last && site.pages[to])
      out.set(to, { to: versionTo(version.prefix, to), title: site.pages[to].title });
  const index = words(path).length ? await getSearch(version.key) : null;
  for (const q of [words(last), words(path)]) {
    if (!index || !q.length) continue;
    for (const h of runSearch(index, q.join(" "))) {
      if (out.size >= 6) break;
      if (!out.has(h.path) && !site.pages[h.path]?.hidden)
        out.set(h.path, { to: versionTo(version.prefix, h.path), title: h.page });
    }
  }
  return [...out.values()];
}

/** The page's HTML for the render. A document must not carry it a second time in its hydration data, so there the
 * property is not enumerable (the encoder skips it) and the client reads it from the DOM (components/article.tsx);
 * a client navigation (`.data`) sends it. */
const withHtml = <T extends object>(page: T, html: string, send: boolean): T & { html?: string } =>
  Object.defineProperty(page, "html", { value: html, enumerable: send });

export async function loader({ request }: Route.LoaderArgs) {
  const { pathname } = new URL(request.url);
  const { version, versions, site, rest } = await locate(pathname);
  const path = pagePath(rest);
  const alias = site.aliases[path];
  // router-relative: React Router adds the basename to a loader's redirect
  if (alias !== undefined) throw redirect(versionTo(version.prefix, alias), 301);
  const page = await getPage(path, version.key);
  if (!page) throw data({ suggestions: await suggestions(site, version, path) }, { status: 404 });
  const order = page.tab ? (site.order[page.tab] ?? []) : [];
  const at = order.indexOf(path);
  const ref = (p: string | undefined) =>
    p === undefined ? null : { path: p, title: site.pages[p]?.title ?? p };
  const features = readFeatures(process.env);
  const latest = await getSite();
  const origin = (process.env.DOCS_PUBLIC_URL ?? "").replace(/\/$/, "");
  const canonical = origin + sitePath(latest.base, Object.hasOwn(latest.pages, path) ? path : "");
  // a client navigation asks for `<path>.data`
  const isData = pathname.endsWith(".data");
  const wide = page.html.includes('class="ref-split"');
  const edit = features.edit
    ? editUrl(process.env.DOCS_EDIT_URL, site.ref, page.source.path)
    : null;
  return {
    page: withHtml(
      {
        path: page.path,
        title: page.title,
        description: page.description,
        // the wide layout has no "On this page"
        toc: wide ? [] : page.toc,
        tab: page.tab,
        wide,
      },
      isData ? page.html : (page.short ?? page.html),
      isData,
    ),
    nav: page.tab ? pruneNav(site.nav[page.tab] ?? [], path) : [],
    prev: at > 0 ? ref(order[at - 1]) : null,
    next: at >= 0 ? ref(order[at + 1]) : null,
    canonical: version.latest ? null : canonical,
    versions: !features.versions
      ? []
      : versions.length > 1
        ? await alternates(versions, path)
        : publicSite(version, path),
    updated: features.last_updated && page.updated ? DATE.format(new Date(page.updated)) : null,
    edit: edit ? { url: edit, command: page.source.command ?? null } : null,
  };
}

export function headers() {
  return { "cache-control": "public, max-age=300", vary: "Accept" };
}

export function meta({ loaderData }: Route.MetaArgs) {
  if (!loaderData) return [{ title: "Ket docs" }];
  const { page, canonical } = loaderData;
  return [
    { title: page.path ? `${page.title} · Ket docs` : "Ket docs" },
    ...(page.description ? [{ name: "description", content: page.description }] : []),
    // older versions and `next` point search engines at the latest (30 §11.1)
    ...(canonical ? [{ tagName: "link", rel: "canonical", href: canonical }] : []),
  ];
}

export default function Page({ loaderData }: Route.ComponentProps) {
  const { page, nav, prev, next, versions, updated, edit } = loaderData;
  return (
    <Shell
      tab={page.tab}
      nav={nav}
      current={page.path}
      toc={page.toc}
      prev={prev}
      next={next}
      wide={page.wide}
      versions={versions}
      updated={updated}
      edit={edit}
    >
      <PageActions key={page.path} path={page.path} title={page.title} />
      <Article html={page.html} />
    </Shell>
  );
}
