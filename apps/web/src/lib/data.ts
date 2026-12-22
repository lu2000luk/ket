// Shapes and helpers of the users / events / cohorts pages (#100). Types mirror the Op outputs in
// server/priv/openapi/ket.json (`@ket/api` generated types) for the fields these pages read.

import { keepPreviousData, type QueryKey, useInfiniteQuery } from "@tanstack/react-query";
import { useEffect, useState } from "react";
import type { IconSpec } from "@/components/icons/entity-icon";
import { type OpInput, type OpName, useApi } from "@/lib/api";
import { OPS } from "@/lib/api/ops.gen";

/** One platform of a user (02 §9.7): an OS name, its type and the latest client on it. */
export interface UserOs {
  name: string;
  type: "mobile" | "desktop" | "server" | "other";
  last_use: string;
  first_use: string;
  event_count: number;
  os_version: string | null;
  associated_client: {
    kind: "browser" | "app" | "server" | "unknown";
    lib: string | null;
    lib_version: string | null;
    browser: string | null;
    browser_version: string | null;
    app_version: string | null;
    device_model: string | null;
  };
}

export interface UserSummary {
  user_id: string;
  app_user_id: string | null;
  first_seen: string | null;
  last_seen: string | null;
  event_count: number;
  country: string | null;
  /** latest use first */
  os: UserOs[];
  app_version: string | null;
  properties: Record<string, unknown>;
}

export interface UserProfile extends UserSummary {
  initial_referring_domain: string | null;
  initial_utm_source: string | null;
  merged_ids: { user_id: string; distinct_id: string | null; reason: string; merged_at: string }[];
  distinct_ids: {
    distinct_id: string;
    first_seen: string;
    last_seen: string;
    event_count: number;
  }[];
}

export interface EventRow {
  uuid: string;
  event: string;
  ts: string;
  distinct_id: string;
  user_id: string;
  session_id: string | null;
  properties: Record<string, unknown>;
  os?: string | null;
  os_version?: string | null;
  browser?: string | null;
  browser_version?: string | null;
  device_type?: string | null;
  device_model?: string | null;
  country?: string | null;
  city?: string | null;
  pathname?: string | null;
  url?: string | null;
  screen_name?: string | null;
  app_version?: string | null;
  lib?: string | null;
  is_bot?: boolean;
}

export interface EventDefinition {
  name: string;
  /** owner item 3n */
  icon?: IconSpec | null;
  description?: string | null;
  tags?: string[];
  verified?: boolean;
  hidden?: boolean;
  builtin?: boolean;
  volume_30d?: number;
  first_seen?: string | null;
  last_seen?: string | null;
}

export interface KvEntry {
  key: string;
  value: unknown;
  version: number | null;
  expires_at: string | null;
}

export interface Cohort {
  id: string;
  name: string;
  description: string | null;
  kind: "dynamic" | "static";
  definition: Record<string, unknown>;
  materializations?: {
    env_id?: string;
    size?: number;
    version?: number;
    materialized_at?: string | null;
    last_error?: string | null;
  }[];
  created_at?: string;
  updated_at?: string;
}

/** One filter / cohort rule as the server takes it (`InsightFilter`, cohort rule). */
export interface Rule {
  scope: string;
  prop?: string | null;
  op: string;
  value?: unknown;
  event?: string;
  days?: number;
  group_type?: string | null;
}

export interface Paged {
  next?: string | null;
}

/**
 * A list Op's pages (`limit`/`after` in, `next` out) as one infinite query; key `[name, input, "pages"]`, so
 * `invalidateOp` after a mutation of the same resource refetches it.
 */
export function useOpPages<P extends Paged>(
  name: OpName,
  input: OpInput,
  opts: {
    enabled?: boolean;
    staleTime?: number;
    refetchInterval?:
      | number
      | false
      | ((q: { state: { data?: { pages: P[] } } }) => number | false);
    refetchOnWindowFocus?: boolean;
  } = {},
) {
  const api = useApi();
  return useInfiniteQuery({
    queryKey: [name, input, "pages"] as QueryKey,
    queryFn: ({ pageParam, signal }) =>
      api.op<P>(name, pageParam ? { ...input, after: pageParam } : input, { signal }),
    initialPageParam: null as string | null,
    getNextPageParam: (last) => last.next ?? null,
    // a typed filter changes the key: keep the old rows on screen (dimmed by `isPlaceholderData`), no skeleton flash
    placeholderData: keepPreviousData,
    ...opts,
  });
}

/**
 * Every page of a list Op as one result shaped like a single page (each array field joined over the pages), for
 * short lists that act on the whole set (a drag reorder, a merged history) instead of a paged grid. The next page
 * loads as soon as one lands; a failed page stops the chain (`isFetchNextPageError`).
 */
export function useOpAll<P extends object>(
  name: OpName,
  input: OpInput,
  opts: { enabled?: boolean; staleTime?: number } = {},
) {
  const api = useApi();
  const q = useInfiniteQuery({
    queryKey: [name, input, "pages"] as QueryKey,
    queryFn: ({ pageParam, signal }) =>
      api.op<P>(name, pageParam ? { ...input, after: pageParam } : input, { signal }),
    initialPageParam: null as string | null,
    getNextPageParam: (last) => (last as Paged).next ?? null,
    // a stable select keeps `data` identical across renders until a page changes
    select: joinAll<P>,
    ...opts,
  });
  const { hasNextPage, isFetchingNextPage, isFetchNextPageError, fetchNextPage } = q;
  useEffect(() => {
    if (hasNextPage && !isFetchingNextPage && !isFetchNextPageError) void fetchNextPage();
  }, [hasNextPage, isFetchingNextPage, isFetchNextPageError, fetchNextPage]);
  return q;
}

function joinAll<P extends object>(d: { pages: P[] }): P {
  return joinPages(d.pages);
}

/** Pages of one list as one page: array fields concatenated, the rest (and `next`) from the last page. */
export function joinPages<P extends object>(pages: readonly P[]): P {
  const out = { ...pages[pages.length - 1] } as Record<string, unknown>;
  for (const k of Object.keys(out))
    if (Array.isArray(out[k]))
      out[k] = pages.flatMap((p) => ((p as Record<string, unknown>)[k] as unknown[]) ?? []);
  return out as P;
}

/**
 * A list Op paged by `limit`/`offset` that answers `total` (events.list_definitions, events.list_properties) as
 * one infinite query: the next offset is the rows loaded so far, until a short page or `total` ends the list.
 */
export function useOffsetPages<P extends { total?: number | null }>(
  name: OpName,
  input: OpInput & { limit: number },
  count: (page: P) => number,
  opts: { enabled?: boolean } = {},
) {
  const api = useApi();
  return useInfiniteQuery({
    queryKey: [name, input, "pages"] as QueryKey,
    queryFn: ({ pageParam, signal }) =>
      api.op<P>(name, pageParam ? { ...input, offset: pageParam } : input, { signal }),
    initialPageParam: 0,
    getNextPageParam: (last, pages) => {
      const loaded = pages.reduce((n, p) => n + count(p), 0);
      const total = typeof last.total === "number" ? last.total : null;
      return count(last) < input.limit || (total !== null && loaded >= total) ? undefined : loaded;
    },
    placeholderData: keepPreviousData,
    ...opts,
  });
}

/** A value as one line of text: strings as they are, the rest as JSON. */
export function showValue(v: unknown): string {
  if (v === null || v === undefined) return "—";
  return typeof v === "string" ? v : JSON.stringify(v);
}

/** Text typed into a value field: JSON when it parses (`42`, `true`, `{"a":1}`), else the text. */
export function parseValue(text: string): unknown {
  const s = text.trim();
  if (s === "") return "";
  try {
    return JSON.parse(s);
  } catch {
    return text;
  }
}

/** The best human label of a user: app user id, email, name, else the `usr_` id. */
export function userLabel(u: Pick<UserSummary, "user_id" | "app_user_id" | "properties">): string {
  const p = u.properties ?? {};
  for (const v of [u.app_user_id, p.email, p.$email, p.name, p.$name])
    if (typeof v === "string" && v && v !== "[pii]") return v;
  return u.user_id;
}

/** Saves `text` (or raw bytes) as a file through a temporary object URL. */
export function downloadText(filename: string, text: string | Uint8Array, type = "text/csv") {
  const url = URL.createObjectURL(new Blob([text as BlobPart], { type }));
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.click();
  // revoking right after click() can cancel the download in Firefox and Safari
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

/**
 * One CSV of export pages that each start with the same header line and end every row (the last too) with a line
 * break: the header once, no blank line between pages.
 */
export function joinCsvPages(pages: string[]): string {
  return pages.map((p, i) => (i === 0 ? p : p.slice(p.indexOf("\n") + 1))).join("");
}

/** `value`, updated only once it has stopped changing for `ms` (typed filters that open connections). */
export function useDebounced<T>(value: T, ms = 400): T {
  const [v, setV] = useState(value);
  useEffect(() => {
    const id = setTimeout(() => setV(value), ms);
    return () => clearTimeout(id);
  }, [value, ms]);
  return v;
}

/** Filter operators of insight filters (`Ket.Query.Vocab`), grouped by what their value is. */
export const OPS_SCALAR = ["eq", "neq", "contains", "not_contains", "regex"] as const;
export const OPS_NUMBER = ["gt", "gte", "lt", "lte"] as const;
export const OPS_LIST = ["in", "nin"] as const;
export const OPS_NONE = ["is_set", "is_not_set"] as const;
export const OPS_DATE = ["before", "after"] as const;
export const FILTER_OPS = [
  ...OPS_SCALAR,
  ...OPS_NUMBER,
  ...OPS_LIST,
  ...OPS_NONE,
  ...OPS_DATE,
  "between",
] as const;

/** A number typed as text, or undefined when empty or not a finite number (never a silent 0). */
function num(text: string): number | undefined {
  const s = text.trim();
  const n = Number(s);
  return s === "" || !Number.isFinite(n) ? undefined : n;
}

/**
 * The server value of a rule's text field for `op`: none, a list (comma separated), a pair, or one value; undefined
 * while a number or pair is incomplete.
 */
export function ruleValue(op: string, text: string): unknown {
  if ((OPS_NONE as readonly string[]).includes(op)) return undefined;
  if ((OPS_LIST as readonly string[]).includes(op))
    return text
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean)
      .map(parseValue);
  if (op === "between") {
    const pair = text.split(",").map(num);
    return pair.length === 2 && pair.every((n) => n !== undefined) ? pair : undefined;
  }
  if ((OPS_NUMBER as readonly string[]).includes(op)) return num(text);
  if ((OPS_DATE as readonly string[]).includes(op)) return text.trim();
  return parseValue(text);
}

/** The text field of a stored rule value (inverse of `ruleValue`). */
export function ruleText(value: unknown): string {
  if (value === undefined || value === null) return "";
  if (Array.isArray(value)) return value.map(showValue).join(", ");
  return showValue(value);
}

/** The tail URL: names as `event[]`, the user, property filters as JSON `[[key, op, value], ...]`. */
export function tailUrl(
  envId: string,
  f: { events: string[]; user: string; props: Rule[] },
): string {
  const path = OPS["events.tail"][1].replace("{env_id}", encodeURIComponent(envId));
  const q = new URLSearchParams();
  for (const e of f.events) q.append("event[]", e);
  if (f.user) q.set("user", f.user);
  if (f.props.length) q.set("props", JSON.stringify(f.props.map((r) => [r.prop, r.op, r.value])));
  const s = q.toString();
  return `/api/v1${path}${s ? `?${s}` : ""}`;
}
