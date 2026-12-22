// Grafana unit ids (`viz.unit` of a tile: `percentunit`, `bytes`, `Bps`, `ops`, …) as number formats, so an imported
// panel reads as it did in Grafana. The ids are Grafana's (packages/grafana-data/src/valueFormats/categories.ts).
import { fmtCompact, fmtNumber, fmtPct, fmtRatio } from "@/components/charts/format";
import { locale } from "@/lib/i18n";

const scaled =
  (step: number, units: string[], per = "") =>
  (n: number) => {
    let v = Math.abs(n);
    let u = 0;
    while (v >= step && u < units.length - 1) {
      v /= step;
      u++;
    }
    const digits = v < 10 && u > 0 ? 1 : 0;
    const s = v.toLocaleString(locale, { maximumFractionDigits: digits });
    return `${n < 0 ? "−" : ""}${s} ${units[u]}${per}`;
  };

const IEC = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
const SI = ["B", "kB", "MB", "GB", "TB", "PB"];
const BITS = ["b", "kb", "Mb", "Gb", "Tb"];
const suffix = (s: string) => (n: number) => `${fmtCompact(n)}${s}`;
const STEPS: [number, string][] = [
  [86_400_000, "d"],
  [3_600_000, "h"],
  [60_000, "min"],
  [1000, "s"],
  [1, "ms"],
  [1e-3, "µs"],
  [0, "ns"],
];
/** A time in the largest unit it fills: 0.042 s → "42 ms", 5400 s → "1.5 h". */
const time = (toMs: number) => (n: number) => {
  const ms = n * toMs;
  if (ms === 0) return "0 s";
  const [size, u] = STEPS.find(([s]) => Math.abs(ms) >= s) ?? STEPS[6];
  return `${fmtNumber(Number((ms / (size || 1e-6)).toPrecision(3)))} ${u}`;
};
const yes = (on: string, off: string) => (n: number) => (n ? on : off);

const UNITS: Record<string, (n: number) => string> = {
  percent: fmtPct,
  percentunit: fmtRatio,
  bytes: scaled(1024, IEC),
  decbytes: scaled(1000, SI),
  kbytes: (n) => scaled(1024, IEC)(n * 1024),
  mbytes: (n) => scaled(1024, IEC)(n * 1024 ** 2),
  gbytes: (n) => scaled(1024, IEC)(n * 1024 ** 3),
  bits: scaled(1024, ["b", "Kib", "Mib", "Gib", "Tib"]),
  decbits: scaled(1000, BITS),
  binBps: scaled(1024, IEC, "/s"),
  Bps: scaled(1000, SI, "/s"),
  binbps: scaled(1024, ["b", "Kib", "Mib", "Gib", "Tib"], "/s"),
  bps: scaled(1000, BITS, "/s"),
  ns: time(1e-6),
  µs: time(1e-3),
  us: time(1e-3),
  ms: time(1),
  s: time(1000),
  m: time(60_000),
  h: time(3_600_000),
  d: time(86_400_000),
  dtdurations: time(1000),
  dtdurationms: time(1),
  hertz: suffix(" Hz"),
  celsius: suffix(" °C"),
  fahrenheit: suffix(" °F"),
  rotrpm: suffix(" rpm"),
  watt: suffix(" W"),
  volt: suffix(" V"),
  amp: suffix(" A"),
  joule: suffix(" J"),
  bool: yes("True", "False"),
  bool_yes_no: yes("Yes", "No"),
  bool_on_off: yes("On", "Off"),
  none: fmtNumber,
};
// requests, operations, reads, writes, events, packets, messages, counts per second or minute
for (const [id, s] of Object.entries({
  ops: " ops/s",
  opm: " ops/min",
  reqps: " req/s",
  reqpm: " req/min",
  rps: " rd/s",
  wps: " wr/s",
  iops: " io/s",
  eps: " events/s",
  epm: " events/min",
  pps: " packets/s",
  mps: " msg/s",
  mpm: " msg/min",
  cps: "/s",
  cpm: "/min",
}))
  UNITS[id] = suffix(s);

/** The units the tile dialog offers (any other id a tile holds is kept and offered too). */
export const COMMON_UNITS = [
  "short",
  "percent",
  "percentunit",
  "bytes",
  "Bps",
  "bps",
  "ms",
  "s",
  "ops",
  "reqps",
  "eps",
  "celsius",
  "hertz",
  "watt",
  "bool_yes_no",
];

/** The format of Grafana unit `unit` with `decimals` places when set; undefined without a unit Ket knows. */
export function unitFormat(id: unknown, decimals?: unknown): ((n: number) => string) | undefined {
  const digits = typeof decimals === "number" ? decimals : undefined;
  const unit = typeof id === "string" && id ? id : digits === undefined ? "" : "short";
  if (!unit) return undefined;
  if (unit === "percent" || unit === "percentunit") {
    if (digits === undefined) return UNITS[unit];
    const f = new Intl.NumberFormat(locale, {
      style: "percent",
      minimumFractionDigits: digits,
      maximumFractionDigits: digits,
    });
    return (n) => f.format(unit === "percent" ? n / 100 : n);
  }
  if (unit === "short" || unit === "none") {
    if (digits !== undefined) {
      const f = new Intl.NumberFormat(locale, {
        minimumFractionDigits: digits,
        maximumFractionDigits: digits,
      });
      return (n) => f.format(n);
    }
    return unit === "none" ? fmtNumber : fmtCompact;
  }
  const money = /^currency([A-Z]{3})$/.exec(unit)?.[1];
  if (money) {
    try {
      const f = new Intl.NumberFormat(locale, {
        style: "currency",
        currency: money,
        notation: "compact",
        maximumFractionDigits: digits ?? 2,
      });
      return (n) => f.format(n);
    } catch {
      return suffix(` ${money}`);
    }
  }
  if (unit.startsWith("suffix:")) return suffix(` ${unit.slice(7)}`);
  if (unit.startsWith("prefix:")) return (n) => `${unit.slice(7)}${fmtCompact(n)}`;
  return Object.hasOwn(UNITS, unit) ? UNITS[unit] : undefined;
}

/** What a unit id reads as in the picker: its own format of a sample value. */
export const unitSample = (unit: string) =>
  (unitFormat(unit) ?? fmtCompact)(
    unit === "percentunit" ? 0.42 : unit === "percent" ? 42 : unit === "bool_yes_no" ? 1 : 1536,
  );

/** Grafana's threshold colors by name, or the color itself when it is a hex or rgb() one. */
const THRESHOLD_TONES: [RegExp, string][] = [
  [/green/, "var(--success-foreground)"],
  [/yellow|orange/, "var(--warning-foreground)"],
  [/red/, "var(--destructive-foreground)"],
  [/blue|purple/, "var(--info-foreground)"],
];

export interface Threshold {
  value: number | null;
  color: string;
}

/** The color of `n` under Grafana thresholds (the highest step it reached); undefined below the first. */
export function thresholdColor(steps: unknown, n: number | null): string | undefined {
  if (!Array.isArray(steps) || n == null) return undefined;
  const hit = (steps as Threshold[])
    .filter((s) => s.value == null || n >= s.value)
    .sort((a, b) => (a.value ?? -Infinity) - (b.value ?? -Infinity))
    .at(-1);
  // the base step says "fine": plain text, not a wall of green
  if (!hit || hit.value == null) return undefined;
  return THRESHOLD_TONES.find(([re]) => re.test(hit.color))?.[1];
}
