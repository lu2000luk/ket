// Externalized UI strings (08 §2.11, U8). English only in v1.
// shortcut: a typed message table + `t()` instead of Paraglide JS 2; switch when a second locale lands (the keys
// carry over as Paraglide message ids).
import { en } from "@/messages/en";

export type MessageKey = keyof typeof en;
export const locale = "en";

export function t(key: MessageKey, vars?: Record<string, string | number>): string {
  const s: string = en[key];
  return vars ? s.replace(/\{(\w+)\}/g, (m, k: string) => (k in vars ? String(vars[k]) : m)) : s;
}

const dateTime = new Intl.DateTimeFormat(locale, { dateStyle: "medium", timeStyle: "short" });
export const formatDateTime = (iso: string) => dateTime.format(new Date(iso));

const relative = new Intl.RelativeTimeFormat(locale, { numeric: "auto" });
const STEPS: [Intl.RelativeTimeFormatUnit, number][] = [
  ["second", 60],
  ["minute", 60],
  ["hour", 24],
  ["day", 30],
  ["month", 12],
  ["year", Number.POSITIVE_INFINITY],
];
/** "3 days ago" for an ISO time (`now` for tests). */
export function formatAgo(iso: string, now = Date.now()): string {
  let v = (new Date(iso).getTime() - now) / 1000;
  for (const [unit, size] of STEPS) {
    if (Math.abs(v) < size) return relative.format(Math.round(v), unit);
    v /= size;
  }
  return relative.format(Math.round(v), "year");
}

const number = new Intl.NumberFormat(locale);
export const formatNumber = (n: number) => number.format(n);

/** "1 day", "30 days". */
export const formatUnit = (n: number, unit: "day" | "hour") =>
  new Intl.NumberFormat(locale, { style: "unit", unit, unitDisplay: "long" }).format(n);

const ROLES = new Set([
  "owner",
  "admin",
  "member",
  "viewer",
  "project_admin",
  "developer",
  "analyst",
]);
/** Label of a built-in role; custom role names show as they are. */
export const roleLabel = (role: string) =>
  ROLES.has(role) ? t(`role.${role}` as MessageKey) : role;
