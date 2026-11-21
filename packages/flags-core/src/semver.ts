// Strict SemVer 2.0 (05 §3.3), same rules as Ket.Flags.Semver: no `v` prefix, no leading zeros in numeric ids,
// build metadata ignored. Numeric ids compare by (length, digits): exact at any size.
export type Semver = [core: string[], pre: string[]];

const NUM = /^(0|[1-9][0-9]*)$/;
const DIGITS = /^[0-9]+$/;
const ID = /^[0-9A-Za-z-]+$/;

export function parseSemver(s: unknown): Semver | null {
  if (typeof s !== "string") return null;
  const plus = s.indexOf("+");
  const build = plus < 0 ? [] : s.slice(plus + 1).split(".");
  if (!build.every((id) => ID.test(id))) return null;
  const main = plus < 0 ? s : s.slice(0, plus);
  const dash = main.indexOf("-");
  const core = (dash < 0 ? main : main.slice(0, dash)).split(".");
  if (core.length !== 3 || !core.every((id) => NUM.test(id))) return null;
  const pre = dash < 0 ? [] : main.slice(dash + 1).split(".");
  if (!pre.every((id) => ID.test(id) && (!DIGITS.test(id) || NUM.test(id)))) return null;
  return [core, pre];
}

const cmpNum = (a: string, b: string): number => a.length - b.length || cmpStr(a, b);
const cmpStr = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);

/** Negative, zero or positive, by SemVer precedence. */
export function compareSemver([ca, pa]: Semver, [cb, pb]: Semver): number {
  for (let i = 0; i < 3; i++) {
    const c = cmpNum(ca[i], cb[i]);
    if (c) return c;
  }
  // a release ranks above any of its pre-releases
  if (!pa.length || !pb.length) return pb.length - pa.length;
  for (let i = 0; i < pa.length && i < pb.length; i++) {
    const na = DIGITS.test(pa[i]);
    const nb = DIGITS.test(pb[i]);
    const c = na && nb ? cmpNum(pa[i], pb[i]) : na ? -1 : nb ? 1 : cmpStr(pa[i], pb[i]);
    if (c) return c;
  }
  return pa.length - pb.length;
}
