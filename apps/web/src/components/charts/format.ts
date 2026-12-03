// Number, percent, duration, money and bucket formats for charts (08 §2.11: Intl with the member's locale; timezone =
// the project's unless the member picks local time).
import { fmtDuration, formats } from "@ket/chart-render/format";
import { fmtBytes } from "@/lib/ai-obs";
import { locale } from "@/lib/i18n";

const f = formats(locale);
// the shared formats (@ket/chart-render: the server render formats exports the same way)
export const fmtNumber = f.number;
export const fmtCompact = f.compact;
/** a 0..1 ratio */
export const fmtRatio = f.ratio;
/** a 0..100 percentage */
export const fmtPct = f.pct;
export { fmtDuration };

const plain = new Intl.NumberFormat(locale, { maximumFractionDigits: 2 });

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

/** A bucket start (epoch seconds) for `interval` in `timeZone` (undefined = the browser's). */
export const fmtBucket = f.bucket;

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
