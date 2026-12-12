import { data, redirect } from "react-router";
import { sitePath } from "../base.ts";
import { Article } from "../components/article.tsx";
import { PageActions } from "../components/page-actions.tsx";
import { Shell } from "../components/shell.tsx";
import { pruneNav } from "../content/nav-prune.ts";
import { getLlms, getPage, getSite, pagePath } from "../content/store.server.ts";
import { readFeatures } from "../features.ts";
import type { Route } from "./+types/page";

const below = (pathname: string, base: string) =>
  base === "/" ? pathname.slice(1) : pathname === base ? "" : pathname.slice(base.length + 1);

const text = (body: string, status: number) =>
  new Response(body, { status, headers: { "content-type": "text/plain; charset=utf-8" } });

// Markdown twins (30 §10.3): `<path>.md` (the home page's is `index.md`), or `Accept: text/markdown` on a page URL.
// The llms files (30 §10.2): `llms.txt`, `llms-full.txt`, `<tab>/llms-full.txt`, `reference/api/<tag>/llms-full.txt`.
const twin: Route.MiddlewareFunction = async ({ request }, next) => {
  const url = new URL(request.url);
  const site = await getSite();
  const rel = below(url.pathname, site.base);
  if (rel === "llms.txt" || rel === "llms-full.txt" || rel.endsWith("/llms-full.txt")) {
    const body = readFeatures(process.env).llms ? await getLlms(rel) : null;
    if (body === null) return text("Not found\n", 404);
    return new Response(body, {
      headers: {
        "content-type": "text/plain; charset=utf-8",
        "cache-control": "public, max-age=300",
      },
    });
  }
  const accept = request.headers.get("accept") ?? "";
  const isMd = rel.endsWith(".md");
  if (!isMd && !(accept.includes("text/markdown") && !accept.includes("text/html"))) return next();
  if (!readFeatures(process.env).markdown) return text("Not found\n", 404);
  const path = pagePath(isMd ? rel.slice(0, -3) : rel);
  const alias = site.aliases[path];
  if (alias !== undefined) {
    const to = isMd ? sitePath(site.base, `${alias || "index"}.md`) : sitePath(site.base, alias);
    return new Response(null, { status: 301, headers: { location: to } });
  }
  const page = await getPage(path);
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

export async function loader({ params }: Route.LoaderArgs) {
  const site = await getSite();
  const path = pagePath(params["*"] ?? "");
  const alias = site.aliases[path];
  // the router prefixes its basename to a loader redirect
  if (alias !== undefined) throw redirect(`/${alias}`, 301);
  const page = await getPage(path);
  if (!page) throw data(null, { status: 404 });
  const order = page.tab ? (site.order[page.tab] ?? []) : [];
  const at = order.indexOf(path);
  const ref = (p: string | undefined) =>
    p === undefined ? null : { path: p, title: site.pages[p]?.title ?? p };
  return {
    page: {
      path: page.path,
      title: page.title,
      description: page.description,
      html: page.html,
      toc: page.toc,
      tab: page.tab,
      wide: page.html.includes('class="ref-split"'),
    },
    nav: page.tab ? pruneNav(site.nav[page.tab] ?? [], path) : [],
    prev: at > 0 ? ref(order[at - 1]) : null,
    next: at >= 0 ? ref(order[at + 1]) : null,
  };
}

export function headers() {
  return { "cache-control": "public, max-age=300", vary: "Accept" };
}

export function meta({ loaderData }: Route.MetaArgs) {
  if (!loaderData) return [{ title: "Ket docs" }];
  const { page } = loaderData;
  return [
    { title: page.path ? `${page.title} · Ket docs` : "Ket docs" },
    ...(page.description ? [{ name: "description", content: page.description }] : []),
  ];
}

export default function Page({ loaderData }: Route.ComponentProps) {
  const { page, nav, prev, next } = loaderData;
  return (
    <Shell
      tab={page.tab}
      nav={nav}
      current={page.path}
      toc={page.toc}
      prev={prev}
      next={next}
      wide={page.wide}
    >
      <PageActions key={page.path} path={page.path} title={page.title} />
      <Article html={page.html} />
    </Shell>
  );
}
