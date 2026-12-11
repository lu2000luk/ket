// Versions (30 §11.1): one per release line `x.y`, from the head of `release/x.y` when that branch exists, else the
// newest tag `vx.y.z`; `next` is master. Pure helpers here; scripts/versions.mjs runs git and extracts the sources.

export interface Version {
  /** `x.y`, `next`, or "" for a build of the checkout without release lines */
  version: string;
  /** the `.data/<key>/` directory and the search index name: `latest`, `x.y` or `next` */
  key: string;
  /** the URL prefix below the base: "" (latest), `v/x.y`, `next` */
  prefix: string;
  /** the branch or tag the content comes from (edit links) */
  ref: string;
  commit: string;
  /** commit date, ISO */
  date: string;
  latest: boolean;
  /** built from the working tree instead of `git archive` */
  checkout: boolean;
}

export interface RefLine {
  refname: string;
  commit: string;
  date: string;
}

export interface Line {
  version: string;
  ref: string;
  commit: string;
  date: string;
}

const BRANCH = /^refs\/(?:heads|remotes\/[^/]+)\/release\/(\d+)\.(\d+)$/;
const TAG = /^refs\/tags\/v(\d+)\.(\d+)\.(\d+)$/;

const cmp = (a: string, b: string) => {
  const [x, y] = [a.split(".").map(Number), b.split(".").map(Number)];
  return x[0] - y[0] || x[1] - y[1] || (x[2] ?? 0) - (y[2] ?? 0);
};

/** The release lines from `git for-each-ref` rows, newest first: a `release/x.y` branch (local before remote) wins
 * over tags; otherwise the highest `vx.y.z` (pre-release tags are ignored). */
export function releaseLines(refs: RefLine[]): Line[] {
  const lines = new Map<string, Line & { rank: number }>();
  for (const r of refs) {
    const b = BRANCH.exec(r.refname);
    const t = TAG.exec(r.refname);
    if (!b && !t) continue;
    const m = (b ?? t) as RegExpExecArray;
    const version = `${Number(m[1])}.${Number(m[2])}`;
    // rank: local branch 3, remote branch 2, tag 1 (+ patch / 1e6 so newer tags win)
    const rank = b
      ? r.refname.startsWith("refs/heads/")
        ? 3
        : 2
      : 1 + Number((t as RegExpExecArray)[3]) / 1e6;
    const ref = b ? `release/${version}` : r.refname.slice("refs/tags/".length);
    const prev = lines.get(version);
    if (!prev || rank > prev.rank)
      lines.set(version, { version, ref, commit: r.commit, date: r.date, rank });
  }
  return [...lines.values()]
    .sort((a, b) => cmp(b.version, a.version))
    .map(({ rank: _rank, ...l }) => l);
}

/** `DOCS_VERSIONS`: comma-separated tokens, unioned. `all-current-major` (default) is every minor of the newest major
 * plus the last minor of each earlier major; `latest` the newest line; `all` every line; `next` adds master; `x.y`
 * names a line; `checkout` builds only the working tree. Unknown lines are returned in `missing`. */
export function selectLines(
  lines: Line[],
  spec: string | undefined,
): { lines: Line[]; next: boolean; checkout: boolean; missing: string[] } {
  const tokens = (spec?.trim() || "all-current-major")
    .split(",")
    .map((t) => t.trim())
    .filter(Boolean);
  const keep = new Set<string>();
  const missing: string[] = [];
  let next = false;
  let checkout = false;
  const major = (v: string) => v.split(".")[0];
  for (const t of tokens) {
    if (t === "next") next = true;
    else if (t === "checkout") checkout = true;
    else if (t === "latest") {
      if (lines[0]) keep.add(lines[0].version);
    } else if (t === "all") for (const l of lines) keep.add(l.version);
    else if (t === "all-current-major") {
      const top = lines[0] ? major(lines[0].version) : null;
      const seen = new Set<string>();
      for (const l of lines) {
        if (major(l.version) === top) keep.add(l.version);
        else if (!seen.has(major(l.version))) keep.add(l.version);
        seen.add(major(l.version));
      }
    } else if (lines.some((l) => l.version === t)) keep.add(t);
    else missing.push(t);
  }
  return { lines: lines.filter((l) => keep.has(l.version)), next, checkout, missing };
}

/** The manifest: `next` first, then the lines newest first; the newest line is `latest` and lives at the base.
 * `head` is the checkout's commit: versions at that commit build from the working tree. With no line kept the
 * checkout is the only, latest version (`label` names it, may be ""). */
export function manifest(opts: {
  lines: Line[];
  next: Line | null;
  head: string | null;
  label?: string;
}): Version[] {
  const out: Version[] = [];
  if (opts.next)
    out.push({
      ...opts.next,
      version: "next",
      key: "next",
      prefix: "next",
      latest: false,
      checkout: opts.next.commit === opts.head,
    });
  for (const [i, l] of opts.lines.entries())
    out.push({
      ...l,
      key: i === 0 ? "latest" : l.version,
      prefix: i === 0 ? "" : `v/${l.version}`,
      latest: i === 0,
      checkout: l.commit === opts.head,
    });
  if (!opts.lines.length)
    out.push({
      version: opts.label ?? "",
      key: "latest",
      prefix: "",
      ref: "HEAD",
      commit: opts.head ?? "",
      date: "",
      latest: true,
      checkout: true,
    });
  return out;
}

/** Splits a path below the base into its version and the page path: `v/1.2/guides/x` → 1.2 + `guides/x`, `next/…`
 * → next; anything else belongs to the latest version. Only versions in `versions` match. */
export function splitVersion(rel: string, versions: Version[]): { version: Version; path: string } {
  const latest = versions.find((v) => v.latest) ?? versions[0];
  for (const v of versions) {
    if (!v.prefix) continue;
    if (rel === v.prefix) return { version: v, path: "" };
    if (rel.startsWith(`${v.prefix}/`)) return { version: v, path: rel.slice(v.prefix.length + 1) };
  }
  return { version: latest, path: rel };
}

/** A version by its key or its label (`1.4` finds the latest when 1.4 is the newest line). */
export const findVersion = (versions: Version[], name: string) =>
  versions.find((v) => v.key === name) ?? versions.find((v) => v.version === name && name !== "");

/** A page path inside a version, as a router `to` (`/v/1.2/guides/x`, `/guides/x`). */
export const versionTo = (prefix: string, path: string) =>
  prefix ? `/${prefix}${path ? `/${path}` : ""}` : `/${path}`;
