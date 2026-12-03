// Number, percent, duration and bucket formats (08 §2.11: Intl with the reader's locale; the zone is the project's
// unless the member picks local time). The dashboard binds them to the member's locale, the server render to the
// export's `locale`.

export type NumFmt = (n: number | null | undefined) => string;

export interface Formats {
  number: NumFmt;
  /** ≥ 10 000 in compact notation */
  compact: NumFmt;
  /** a 0..1 ratio */
  ratio: NumFmt;
  /** a 0..100 percentage */
  pct: NumFmt;
  /** seconds */
  duration: NumFmt;
  /** a bucket start (epoch seconds) for `interval` in `timeZone` (undefined = the runtime's) */
  bucket: (ts: number, interval?: string | null, timeZone?: string) => string;
}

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

const withTime = new Set(["minute", "hour"]);

export function formats(locale?: string): Formats {
  const compact = new Intl.NumberFormat(locale, {
    notation: "compact",
    maximumFractionDigits: 1,
  });
  const plain = new Intl.NumberFormat(locale, { maximumFractionDigits: 2 });
  const pct = new Intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 1 });
  return {
    number: (n) => (n == null ? "–" : plain.format(n)),
    compact: (n) => (n == null ? "–" : Math.abs(n) >= 10_000 ? compact.format(n) : plain.format(n)),
    ratio: (n) => (n == null ? "–" : pct.format(n)),
    pct: (n) => (n == null ? "–" : pct.format(n / 100)),
    duration: fmtDuration,
    bucket(ts, interval, timeZone) {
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
    },
  };
}
