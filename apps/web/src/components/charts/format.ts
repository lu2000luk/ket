// Number, percent, duration, money and bucket formats for charts (08 §2.11: Intl with the member's locale; timezone =
// the project's unless the member picks local time).
import { fmtBytes } from "@/lib/ai-obs";
import { locale } from "@/lib/i18n";

const compact = new Intl.NumberFormat(locale, { notation: "compact", maximumFractionDigits: 1 });
const plain = new Intl.NumberFormat(locale, { maximumFractionDigits: 2 });
const pct = new Intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 1 });

export const fmtNumber = (n: number | null | undefined) => (n == null ? "–" : plain.format(n));
export const fmtCompact = (n: number | null | undefined) =>
  n == null ? "–" : Math.abs(n) >= 10_000 ? compact.format(n) : plain.format(n);
/** a 0..1 ratio */
export const fmtRatio = (n: number | null | undefined) => (n == null ? "–" : pct.format(n));
/** a 0..100 percentage */
export const fmtPct = (n: number | null | undefined) => (n == null ? "–" : pct.format(n / 100));

/** Seconds as `1h 5m`, `3m 20s`, `45s`, `120ms`. */
export function fmtDuration(s: number | null | undefined): string {
  if (s == null) return "–";
  if (s < 1) return `${Math.round(s * 1000)}ms`;
  // round once, so 119.6 s is "2m 0s", not "1m 60s"
  s = Math.round(s);
  const d = Math.floor(s / 86_400);
  const h = Math.floor((s % 86_400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  if (d) return `${d}d ${h}h`;
  if (h) return `${h}h ${m}m`;
  if (m) return `${m}m ${sec}s`;
  return `${sec}s`;
}

/** Micros of `currency` (revenue amounts, 02 §7.8). */
export function fmtMicros(micros: number | null | undefined, currency = "USD"): string {
  if (micros == null) return "–";
  try {
    return new Intl.NumberFormat(locale, { style: "currency", currency }).format(micros / 1e6);
  } catch {
    return `${plain.format(micros / 1e6)} ${currency}`;
  }
}

/** Money in micros, compact for narrow columns and axes ($19.8K). */
export function fmtMicrosCompact(micros: number, currency = "USD"): string {
  try {
    return new Intl.NumberFormat(locale, {
      style: "currency",
      currency,
      notation: "compact",
      maximumFractionDigits: 1,
    }).format(micros / 1e6);
  } catch {
    return `${fmtCompact(micros / 1e6)} ${currency}`;
  }
}

/** The axis/tooltip formatter of a chart's value format (SQL chart options). percent: a 0..1 ratio; duration:
 * seconds; currency: whole units of `currency`. */
export function valueFormat(
  kind?: "number" | "percent" | "currency" | "bytes" | "duration",
  currency = "USD",
): (n: number) => string {
  switch (kind) {
    case "percent":
      return fmtRatio;
    case "duration":
      return fmtDuration;
    case "bytes":
      return (n) => (n < 0 ? `−${fmtBytes(-n)}` : fmtBytes(n));
    case "currency": {
      let f: Intl.NumberFormat;
      try {
        f = new Intl.NumberFormat(locale, {
          style: "currency",
          currency,
          notation: "compact",
          maximumFractionDigits: 2,
        });
      } catch {
        return fmtCompact;
      }
      return (n) => f.format(n);
    }
    default:
      return fmtCompact;
  }
}

const withTime = new Set(["minute", "hour"]);

/** A bucket start (epoch seconds) for `interval` in `timeZone` (undefined = the browser's). */
export function fmtBucket(ts: number, interval?: string | null, timeZone?: string): string {
  const opts: Intl.DateTimeFormatOptions = withTime.has(interval ?? "")
    ? { dateStyle: "medium", timeStyle: "short" }
    : interval === "month"
      ? { year: "numeric", month: "long" }
      : interval === "year"
        ? { year: "numeric" }
        : { dateStyle: "medium" };
  try {
    return new Intl.DateTimeFormat(locale, { ...opts, timeZone }).format(new Date(ts * 1000));
  } catch {
    return new Intl.DateTimeFormat(locale, opts).format(new Date(ts * 1000));
  }
}

/** `tz` when Intl knows it, else undefined (a half-typed name must not reach uPlot, which throws on it). */
export function safeTimeZone(tz: string | null | undefined): string | undefined {
  if (!tz) return undefined;
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: tz });
    return tz;
  } catch {
    return undefined;
  }
}
