// Search entry kinds and hit shape (30 §9), shared by the build, the server routes and the dialog. No MiniSearch
// here, so the dialog's chunk stays small until the index is opened.

export const SEARCH_KINDS = [
  "page",
  "op",
  "toolset",
  "util",
  "hook",
  "event",
  "env",
  "bill",
] as const;
export type SearchKind = (typeof SEARCH_KINDS)[number];

export const KIND_LABEL: Record<SearchKind, string> = {
  page: "Pages",
  op: "API",
  toolset: "MCP toolsets",
  util: "Script API",
  hook: "Hooks",
  event: "Webhook events",
  env: "Environment variables",
  bill: "bill.toml",
};

/** One indexed document: a heading section of a prose page or one reference entry. */
export interface SearchDoc {
  id: string;
  /** the section heading or the entry's name */
  title: string;
  /** context searched with a lower weight: page title, parent heading, method and path, signature */
  headings: string;
  body: string;
  kind: SearchKind;
  /** the tab's path, "" outside every tab */
  tab: string;
  /** site path of the page */
  path: string;
  /** heading or entry id on that page, "" for its top */
  anchor: string;
  /** the page's title (shown as context when the hit is a section) */
  page: string;
  snippet: string;
}

export interface SearchHit {
  path: string;
  anchor: string;
  title: string;
  page: string;
  kind: SearchKind;
  tab: string;
  snippet: string;
  score: number;
  /** document terms that matched, for highlighting */
  terms: string[];
}

export const isKind = (k: string): k is SearchKind =>
  (SEARCH_KINDS as readonly string[]).includes(k);

/** `path#anchor` below the base, as a router `to` (`/guides/alerts#rules`; `/v/1.2/guides/alerts` with a version
 * prefix). */
export const hitTo = (h: { path: string; anchor: string }, prefix = "") =>
  `/${prefix ? `${prefix}${h.path ? "/" : ""}` : ""}${h.path}${h.anchor ? `#${h.anchor}` : ""}`;
