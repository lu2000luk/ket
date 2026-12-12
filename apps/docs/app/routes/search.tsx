import { Form, Link } from "react-router";
import { groupHits, HitText } from "../components/search.tsx";
import { Shell } from "../components/shell.tsx";
import { parseQuery, runSearch } from "../content/search.ts";
import { hitTo, KIND_LABEL, SEARCH_KINDS } from "../content/search-kinds.ts";
import { getSearch, getVersionSite } from "../content/store.server.ts";
import { readFeatures } from "../features.ts";
import type { Route } from "./+types/search";

// `<base>/search?q=&tab=&kind=` (30 §9): the search page that works without JavaScript, from the same index as
// `api/search` and the dialog. The `static` target has no server and leaves this route out (routes.ts).
export async function loader({ request }: Route.LoaderArgs) {
  if (!readFeatures(process.env).search) throw new Response(null, { status: 404 });
  const parsed = parseQuery(new URL(request.url).searchParams, 50);
  const query =
    "query" in parsed ? parsed.query : { q: "", version: null, tab: null, kind: null, limit: 50 };
  // `version` (a key or label, 30 §11.1) searches that version; links stay inside it
  const [site, index] = await Promise.all([
    getVersionSite(query.version),
    getSearch(query.version),
  ]);
  if (!site) throw new Response(null, { status: 404 });
  const hits = index && query.q.trim() ? runSearch(index, query.q, query) : [];
  return {
    q: query.q,
    tab: query.tab ?? "",
    kind: query.kind ?? "",
    tabs: site.tabs,
    hits,
    version: site.prefix ? site.version : "",
    prefix: site.prefix ?? "",
  };
}

export function headers() {
  return { "cache-control": "public, max-age=300" };
}

export function meta({ loaderData }: Route.MetaArgs) {
  const q = loaderData?.q.trim();
  return [
    { title: q ? `${q} · Search · Ket docs` : "Search · Ket docs" },
    { name: "robots", content: "noindex" },
  ];
}

const control =
  "h-8 rounded-lg border border-gray-400 bg-transparent px-2.5 text-body outline-none focus-visible:ring-2 focus-visible:ring-ring";

export default function SearchPage({ loaderData }: Route.ComponentProps) {
  const { q, tab, kind, tabs, hits, version, prefix } = loaderData;
  const query = q.trim();
  const tabTitle = (path: string) => tabs.find((t) => t.path === path)?.title;
  return (
    <Shell tab={null} nav={[]} current="search" toc={[]} prev={null} next={null}>
      <h1 className="mb-6 font-semibold text-[1.75rem] leading-9 tracking-[-0.02em]">Search</h1>
      <Form
        method="get"
        action="/search"
        reloadDocument
        role="search"
        className="flex flex-wrap gap-2"
      >
        {version && <input type="hidden" name="version" value={version} />}
        <input
          type="search"
          name="q"
          defaultValue={q}
          aria-label="Search docs"
          placeholder="Search docs"
          maxLength={200}
          className={`${control} min-w-0 flex-[1_1_240px]`}
        />
        <select name="tab" defaultValue={tab} aria-label="Section" className={control}>
          <option value="">All sections</option>
          {tabs.map((t) => (
            <option key={t.path} value={t.path}>
              {t.title}
            </option>
          ))}
        </select>
        <select name="kind" defaultValue={kind} aria-label="Type" className={control}>
          <option value="">All types</option>
          {SEARCH_KINDS.map((k) => (
            <option key={k} value={k}>
              {KIND_LABEL[k]}
            </option>
          ))}
        </select>
        <button
          type="submit"
          className="h-8 rounded-lg bg-primary px-3 font-medium text-primary-foreground text-body hover:opacity-90 focus-visible:outline-2 focus-visible:outline-ring focus-visible:outline-offset-2"
        >
          Search
        </button>
      </Form>
      {query && (
        <p role="status" className="mt-6 text-meta text-muted-foreground">
          {hits.length
            ? `${hits.length}${hits.length === 50 ? "+" : ""} results`
            : `No results for “${query}”`}
        </p>
      )}
      <div className="search-hits mt-2 flex flex-col">
        {groupHits(hits).map(([k, hs]) => (
          <section key={k} aria-label={KIND_LABEL[k]} className="mt-4">
            <h2 className="px-2.5 pb-1 font-medium text-meta text-muted-foreground">
              {KIND_LABEL[k]}
            </h2>
            <ul className="flex flex-col">
              {hs.map((h) => (
                <li key={`${h.path}#${h.anchor}`}>
                  <Link
                    to={hitTo(h, prefix)}
                    className="flex min-h-10 items-center gap-3 rounded-lg px-2.5 py-2 hover:bg-gray-200 focus-visible:outline-2 focus-visible:outline-ring"
                  >
                    <HitText hit={h} tabTitle={tabTitle(h.tab)} />
                  </Link>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </div>
    </Shell>
  );
}
