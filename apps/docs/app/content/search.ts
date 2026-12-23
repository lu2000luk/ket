// The search index (30 §9): one MiniSearch index per version, built at step 2 of the pipeline, loaded by the
// dialog in the browser and by `api/search` and the no-JS search page on the server. The options must be the same
// at build and load, so they live here once.
import MiniSearch, { type Options, type SearchResult } from "minisearch";
import { isKind, type SearchDoc, type SearchHit, type SearchKind } from "./search-kinds.ts";

export const INDEX_OPTIONS: Options<SearchDoc> = {
  idField: "id",
  fields: ["title", "headings", "body"],
  storeFields: ["path", "anchor", "title", "page", "kind", "tab", "snippet"],
  // also splits on symbols (backticks, `|`, `<>`), which the default keeps inside terms
  tokenize: (text) => text.split(/[\s\p{P}\p{S}]+/u).filter(Boolean),
};

export type SearchIndex = MiniSearch<SearchDoc>;

// MiniSearch serializes a posting as `{field: {doc: frequency}}`; as per-field lists of [step to the next doc] (or
// [-step - 1, frequency] above 1) the gzipped postings are 40 % smaller.
type Postings = Record<string, Record<string, number>>;

const pack = (p: Postings) =>
  Object.entries(p).map(([field, docs]) => {
    let last = 0;
    return [
      Number(field),
      ...Object.entries(docs).flatMap(([doc, n]) => {
        const step = Number(doc) - last;
        last += step;
        return n === 1 ? [step] : [-step - 1, n];
      }),
    ];
  });

function unpack(lists: number[][]): Postings {
  const out: Postings = {};
  for (const [field, ...l] of lists) {
    const docs: Record<string, number> = {};
    let doc = 0;
    for (let i = 0; i < l.length; i++) {
      const v = l[i];
      doc += v < 0 ? -v - 1 : v;
      docs[doc] = v < 0 ? l[++i] : 1;
    }
    out[field] = docs;
  }
  return out;
}

export function buildIndex(docs: SearchDoc[]): string {
  const ms = new MiniSearch<SearchDoc>(INDEX_OPTIONS);
  ms.addAll(docs);
  const json = ms.toJSON();
  return JSON.stringify({ ...json, index: json.index.map(([t, p]) => [t, pack(p as Postings)]) });
}

export function loadIndex(text: string): SearchIndex {
  const json = JSON.parse(text);
  json.index = json.index.map(([t, p]: [string, number[][]]) => [t, unpack(p)]);
  return MiniSearch.loadJS<SearchDoc>(json, INDEX_OPTIONS);
}

export interface SearchFilter {
  tab?: string | null;
  kind?: SearchKind | null;
  limit?: number;
}

/** Ranked hits for `query`: every term must match (prefix, fuzzy on longer terms); when nothing does, any term.
 * A hit whose title is the query itself (an operationId, a hook id, an env var) comes first. */
export function runSearch(index: SearchIndex, query: string, f: SearchFilter = {}): SearchHit[] {
  const q = query.trim().slice(0, 200);
  if (!q) return [];
  const filter = (r: SearchResult) => (!f.tab || r.tab === f.tab) && (!f.kind || r.kind === f.kind);
  // an identifier-like query (`flags.list`, `KET_PUBLIC`, `initialPickModel`) wants that name
  const ident = /^[\w.$-]+$/.test(q) && /[._$A-Z]/.test(q);
  const opts = {
    boost: { title: 4, headings: 1.5 },
    prefix: true,
    fuzzy: (term: string) => (term.length > 4 ? 0.2 : false),
    // the 1 185 short Op entries outrank prose by length alone: guides get a little back, a whole page (its title
    // is the topic) more than one of its sections
    boostDocument: (_id: unknown, _term: string, stored?: Record<string, unknown>) =>
      stored?.kind !== "page" ? 1 : stored.anchor || ident ? 1.5 : 2,
    filter,
  };
  let res = index.search(q, { ...opts, combineWith: "AND" });
  if (!res.length) res = index.search(q, opts);
  // the exact title first, then (identifiers only) titles starting with it
  const want = q.toLowerCase();
  const tier = (r: SearchResult) => {
    const t = String(r.title).toLowerCase();
    // a whole page named like the query, then an exact entry; a prose section only for identifiers ("Flags" is
    // a heading in a dozen SDK pages)
    if (t === want) return !r.anchor ? 3 : ident || r.kind !== "page" ? 2 : 0;
    return ident && t.startsWith(want) ? 1 : 0;
  };
  res.sort((a, b) => tier(b) - tier(a) || b.score - a.score);
  return res.slice(0, f.limit ?? 20).map((r) => ({
    path: r.path,
    anchor: r.anchor,
    title: r.title,
    page: r.page,
    kind: r.kind,
    tab: r.tab,
    snippet: r.snippet,
    score: Math.round(r.score * 1000) / 1000,
    terms: r.terms,
  }));
}

export interface SearchQuery {
  q: string;
  version: string | null;
  tab: string | null;
  kind: SearchKind | null;
  limit: number;
}

/** The query of a search URL, or the field errors. `limit` defaults to `fallbackLimit` (1–50). */
export function parseQuery(
  params: URLSearchParams,
  fallbackLimit: number,
): { query: SearchQuery } | { errors: Record<string, string> } {
  const errors: Record<string, string> = {};
  const q = params.get("q") ?? "";
  if (q.length > 200) errors.q = "at most 200 characters";
  const kind = params.get("kind") || null;
  if (kind && !isKind(kind)) errors.kind = "unknown kind";
  const rawLimit = params.get("limit");
  const limit = rawLimit ? Number(rawLimit) : fallbackLimit;
  if (!Number.isInteger(limit) || limit < 1 || limit > 50) errors.limit = "an integer from 1 to 50";
  const version = params.get("version") || null;
  if (version && !/^[\w.-]{1,40}$/.test(version)) errors.version = "not a version";
  if (Object.keys(errors).length) return { errors };
  return {
    query: { q, version, tab: params.get("tab") || null, kind: kind as SearchKind | null, limit },
  };
}
