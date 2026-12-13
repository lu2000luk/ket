import { sitePath } from "../base.ts";
import { parseQuery, runSearch } from "../content/search.ts";
import { getSearch, getVersionSite } from "../content/store.server.ts";
import { readFeatures } from "../features.ts";
import type { Route } from "./+types/search-api";

// `GET <base>/api/search?q=&version=&tab=&kind=&limit=` (30 §9): JSON from the same index as the dialog, for the
// no-JS search page, the site's MCP (#605) and scripts. Errors use Ket's problem shape.

const problem = (
  status: number,
  code: string,
  title: string,
  details: Record<string, string> = {},
) =>
  Response.json(
    { type: `urn:ket:error:${code}`, title, status, code, details },
    {
      status,
      headers: { "content-type": "application/problem+json", "cache-control": "no-store" },
    },
  );

export async function loader({ request }: Route.LoaderArgs) {
  if (!readFeatures(process.env).search) return problem(404, "not_found", "Not found");
  const parsed = parseQuery(new URL(request.url).searchParams, 10);
  if ("errors" in parsed) return problem(400, "invalid_input", "Invalid input", parsed.errors);
  const { query } = parsed;
  const [site, index] = await Promise.all([
    getVersionSite(query.version),
    getSearch(query.version),
  ]);
  if (!site || !index)
    return problem(404, "not_found", "No such version", { version: query.version ?? "" });
  const origin = (process.env.DOCS_PUBLIC_URL ?? "").replace(/\/$/, "");
  const results = runSearch(index, query.q, query).map(({ terms: _terms, ...h }) => ({
    ...h,
    url: origin + sitePath(site.base, h.path) + (h.anchor ? `#${h.anchor}` : ""),
  }));
  return Response.json(
    { query: query.q, version: site.label || site.version, results },
    { headers: { "cache-control": "public, max-age=300" } },
  );
}
