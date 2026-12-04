// Backup dashboard helpers (13 §11): the plan editor's cron preview (next runs in the plan's time zone), the GFS
// retention preview (how many files a plan keeps after a year), scope labels, the generated passphrase and the
// chunked upload of a .ketbak file for restore (13 §6.6: Content-Range chunks, 308 per chunk, 201 at the end).

import { t } from "@/lib/i18n";
import { describeCron } from "@/lib/reports";

/** describeCron plus the hourly shapes backup plans use (every hour, every N hours). */
export function describeSchedule(cron: string): string {
  const m = /^(\d{1,2}) \*(?:\/(\d{1,2}))? \* \* \*$/.exec(cron.trim());
  if (!m || Number(m[1]) > 59) return describeCron(cron);
  const mm = m[1].padStart(2, "0");
  return m[2] ? t("bk.every_n_hours", { n: Number(m[2]), m: mm }) : t("bk.every_hour", { m: mm });
}

export interface Cron {
  minute: number[];
  hour: number[];
  dom: number[];
  month: number[];
  /** 0 = Sunday … 6 */
  dow: number[];
  domAny: boolean;
  dowAny: boolean;
}

const MONTHS = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
const DAYS = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];

function field(src: string, min: number, max: number, names?: string[]): number[] | null {
  const out = new Set<number>();
  const num = (s: string) => {
    const i = names?.indexOf(s.toLowerCase()) ?? -1;
    if (i >= 0) return i + (names === MONTHS ? 1 : 0);
    return /^\d+$/.test(s) ? Number(s) : Number.NaN;
  };
  for (const part of src.split(",")) {
    const m = /^(\*|([a-z0-9]+)(?:-([a-z0-9]+))?)(?:\/(\d+))?$/i.exec(part);
    if (!m) return null;
    const step = m[4] ? Number(m[4]) : 1;
    let lo = min;
    let hi = max;
    if (m[1] !== "*") {
      lo = num(m[2]);
      hi = m[3] ? num(m[3]) : m[4] ? max : lo;
    }
    if (!Number.isInteger(lo) || !Number.isInteger(hi) || step < 1) return null;
    if (lo < min || hi > max || lo > hi) return null;
    for (let v = lo; v <= hi; v += step) out.add(v);
  }
  return [...out].sort((a, b) => a - b);
}

/** A 5-field cron expression (`*`, lists, ranges, steps, month and weekday names; weekday 7 is Sunday), or null. */
export function parseCron(expr: string): Cron | null {
  const parts = expr.trim().split(/\s+/);
  if (parts.length !== 5) return null;
  const minute = field(parts[0], 0, 59);
  const hour = field(parts[1], 0, 23);
  const dom = field(parts[2], 1, 31);
  const month = field(parts[3], 1, 12, MONTHS);
  const dowRaw = field(parts[4], 0, 7, DAYS);
  if (!minute || !hour || !dom || !month || !dowRaw) return null;
  const dow = [...new Set(dowRaw.map((d) => d % 7))].sort((a, b) => a - b);
  return {
    minute,
    hour,
    dom,
    month,
    dow,
    domAny: parts[2] === "*",
    dowAny: parts[4] === "*",
  };
}

/** Standard cron day rule: with both day fields restricted a day matches either. */
export function dayMatches(c: Cron, dom: number, month: number, dow: number): boolean {
  if (!c.month.includes(month)) return false;
  if (c.domAny && c.dowAny) return true;
  if (c.domAny) return c.dow.includes(dow);
  if (c.dowAny) return c.dom.includes(dom);
  return c.dom.includes(dom) || c.dow.includes(dow);
}

const WEEKDAY: Record<string, number> = { Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6 };
const formatters = new Map<string, Intl.DateTimeFormat>();

/** The wall clock of `ms` in `tz` (an invalid zone falls back to UTC). */
function wall(ms: number, tz: string) {
  let f = formatters.get(tz);
  if (!f) {
    try {
      f = new Intl.DateTimeFormat("en-US", {
        timeZone: tz,
        hourCycle: "h23",
        year: "numeric",
        month: "numeric",
        day: "numeric",
        hour: "numeric",
        minute: "numeric",
        weekday: "short",
      });
    } catch {
      return wall(ms, "UTC");
    }
    formatters.set(tz, f);
  }
  const p: Record<string, string> = {};
  for (const x of f.formatToParts(new Date(ms))) p[x.type] = x.value;
  return {
    month: Number(p.month),
    day: Number(p.day),
    hour: Number(p.hour) % 24,
    minute: Number(p.minute),
    dow: WEEKDAY[p.weekday] ?? 0,
  };
}

/** True when `tz` is an IANA zone this browser knows. */
export function validZone(tz: string): boolean {
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: tz });
    return tz.trim() !== "";
  } catch {
    return false;
  }
}

/** The next `n` times (after `from`) `expr` fires on the wall clock of `tz`; [] for an invalid expression. */
export function nextRuns(expr: string, tz: string, from: Date, n = 3): Date[] {
  const c = parseCron(expr);
  if (!c) return [];
  const MIN = 60_000;
  const out: Date[] = [];
  let ms = Math.floor(from.getTime() / MIN) * MIN + MIN;
  // a guard of ~15 years of day jumps: an expression like `0 0 31 2 *` never fires
  for (let i = 0; i < 20_000 && out.length < n; i++) {
    const w = wall(ms, tz);
    if (!dayMatches(c, w.day, w.month, w.dow)) {
      // to the next local midnight; an hour short so a 23 h DST day cannot jump past one
      const left = 24 * 60 - (w.hour * 60 + w.minute);
      ms += Math.max(1, left > 60 ? left - 60 : left) * MIN;
    } else if (!c.hour.includes(w.hour)) ms += (60 - w.minute) * MIN;
    else if (!c.minute.includes(w.minute)) ms += MIN;
    else {
      out.push(new Date(ms));
      ms += MIN;
    }
  }
  return out;
}

export interface Retention {
  keep_last?: number;
  daily?: number;
  weekly?: number;
  monthly?: number;
  yearly?: number;
}

const DAY = 86_400_000;
const isoWeek = (d: Date) => {
  // ISO 8601: the week of the Thursday of this week
  const t = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate()));
  t.setUTCDate(t.getUTCDate() + 3 - ((t.getUTCDay() + 6) % 7));
  const jan4 = new Date(Date.UTC(t.getUTCFullYear(), 0, 4));
  return `${t.getUTCFullYear()}-${Math.round((t.getTime() - jan4.getTime()) / (7 * DAY))}`;
};

/**
 * How many backups a scheduled plan keeps after running a whole year up to `now` (Ket.Backups.Retention: the
 * newest `keep_last`, plus the newest per day / ISO week / month / year for that many buckets that have a backup,
 * a backup counting once however many rules keep it). Null for a manual-only plan or an invalid schedule.
 */
export function retentionPreview(r: Retention, schedule: string | null, now: Date): number | null {
  const c = schedule?.trim() ? parseCron(schedule) : null;
  if (!c) return null;
  const perDay = c.hour.length * c.minute.length;
  // the firing days of the past year, newest first (calendar days; a zone shifts them, never their count)
  const days: Date[] = [];
  const end = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  for (let i = 0; i < 366; i++) {
    const d = new Date(end - i * DAY);
    if (dayMatches(c, d.getUTCDate(), d.getUTCMonth() + 1, d.getUTCDay())) days.push(d);
  }
  // a backup is `<day index>:<n>` with n = 0 the day's newest
  const kept = new Set<string>();
  let left = Math.max(0, r.keep_last ?? 0);
  for (let i = 0; i < days.length && left > 0; i++)
    for (let n = 0; n < perDay && left > 0; n++, left--) kept.add(`${i}:${n}`);
  const bucket = (count: number | undefined, key: (d: Date) => string) => {
    const seen = new Set<string>();
    for (let i = 0; i < days.length && seen.size < (count ?? 0); i++) {
      const k = key(days[i]);
      if (seen.has(k)) continue;
      seen.add(k);
      kept.add(`${i}:0`);
    }
  };
  bucket(r.daily, (d) => d.toISOString().slice(0, 10));
  bucket(r.weekly, isoWeek);
  bucket(r.monthly, (d) => d.toISOString().slice(0, 7));
  bucket(r.yearly, (d) => d.toISOString().slice(0, 4));
  return kept.size;
}

export type ScopeKind = "instance" | "org" | "project" | "env";

/** A random passphrase: 6 words of 5 base32 characters (≈ 150 bits), easy to read back and type. */
export function generatePassphrase(): string {
  const alphabet = "abcdefghijkmnpqrstuvwxyz23456789";
  const bytes = new Uint8Array(30);
  crypto.getRandomValues(bytes);
  const chars = [...bytes].map((b) => alphabet[b % alphabet.length]).join("");
  return chars.match(/.{5}/g)?.join("-") ?? chars;
}

/** Raw → stored ratio as "4.4×" (null when unknown). */
export function ratio(raw: number | null | undefined, stored: number | null | undefined) {
  if (!raw || !stored) return null;
  return `${(raw / stored).toFixed(raw / stored >= 10 ? 0 : 1)}×`;
}

/** Seconds between two ISO times, null while running. */
export function durationSec(start: string | null | undefined, end: string | null | undefined) {
  if (!start || !end) return null;
  return Math.max(0, Math.round((Date.parse(end) - Date.parse(start)) / 1000));
}

export interface UploadResult {
  backup_id: string;
}

/**
 * PUTs `file` to an upload URL in `Content-Range` chunks of at most `chunk` bytes, resuming from the server's
 * `Range` after each 308; resolves with the 201 body. `onProgress` gets the bytes the server holds.
 */
export async function uploadChunks(
  url: string,
  file: Blob,
  chunk: number,
  onProgress: (sent: number) => void,
  signal?: AbortSignal,
  fetcher: typeof fetch = fetch,
): Promise<UploadResult> {
  const total = file.size;
  let start = 0;
  for (let attempt = 0; attempt < 10_000; attempt++) {
    const end = Math.min(total, start + chunk);
    const res = await fetcher(url, {
      method: "PUT",
      credentials: "same-origin",
      headers: {
        "content-type": "application/octet-stream",
        "content-range": `bytes ${start}-${end - 1}/${total}`,
      },
      body: file.slice(start, end),
      signal,
    });
    if (res.status === 201) {
      onProgress(total);
      return (await res.json()) as UploadResult;
    }
    if (res.status === 308 || res.status === 409) {
      // `Range: bytes=0-<last>` is what the server holds; continue after it
      const held = /bytes=0-(\d+)/.exec(res.headers.get("range") ?? "");
      // no Range header: nothing held yet
      const next = held ? Number(held[1]) + 1 : 0;
      if (res.status === 409 && next === start) throw new Error(`upload refused (${res.status})`);
      start = next;
      onProgress(start);
      continue;
    }
    let message = `upload failed (${res.status})`;
    try {
      const body = (await res.json()) as { detail?: string; title?: string };
      message = body.detail ?? body.title ?? message;
    } catch {
      // not JSON: keep the status line
    }
    throw new Error(message);
  }
  throw new Error("upload did not finish");
}
