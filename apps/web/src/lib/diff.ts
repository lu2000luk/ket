// A line diff for the agent's proposed script files against the editor buffer (08 §13 agent helpers): unified
// hunks with 3 lines of context, rendered by the agent card's diff view.

/** `+`/`-`/` ` lines of the edit from `a` to `b` (an LCS over lines). */
export function lineDiff(a: string, b: string): string[] {
  const x = a === "" ? [] : a.split("\n");
  const y = b === "" ? [] : b.split("\n");
  // the common head and tail cost nothing: only the middle goes through the table
  let head = 0;
  while (head < x.length && head < y.length && x[head] === y[head]) head++;
  let tail = 0;
  while (
    tail < x.length - head &&
    tail < y.length - head &&
    x[x.length - 1 - tail] === y[y.length - 1 - tail]
  )
    tail++;
  const xs = x.slice(head, x.length - tail);
  const ys = y.slice(head, y.length - tail);
  const out: string[] = x.slice(0, head).map((l) => ` ${l}`);
  // shortcut: a middle over 4M cells is shown as all removed then all added; a real Myers diff when files grow
  if (xs.length * ys.length > 4_000_000) {
    out.push(...xs.map((l) => `-${l}`), ...ys.map((l) => `+${l}`));
  } else {
    const n = xs.length;
    const m = ys.length;
    const lcs: Uint32Array[] = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
    for (let i = n - 1; i >= 0; i--)
      for (let j = m - 1; j >= 0; j--)
        lcs[i][j] =
          xs[i] === ys[j] ? lcs[i + 1][j + 1] + 1 : Math.max(lcs[i + 1][j], lcs[i][j + 1]);
    let i = 0;
    let j = 0;
    while (i < n || j < m) {
      if (i < n && j < m && xs[i] === ys[j]) {
        out.push(` ${xs[i++]}`);
        j++;
        // removals first, as unified diffs read
      } else if (i < n && (j === m || lcs[i + 1][j] >= lcs[i][j + 1])) out.push(`-${xs[i++]}`);
      else out.push(`+${ys[j++]}`);
    }
  }
  out.push(...x.slice(x.length - tail).map((l) => ` ${l}`));
  return out;
}

export interface FileDiff {
  path: string;
  status: "added" | "changed" | "deleted";
  added: number;
  removed: number;
  /** unified text: `@@ -a,b +c,d @@` headers and the lines of each hunk */
  unified: string;
}

/** Unified hunks of `lines` (from `lineDiff`) with `context` lines around each change. */
export function hunks(lines: string[], context = 3): string {
  const changed = lines.map((l) => l[0] !== " ");
  const keep = changed.map((_, i) => {
    for (let k = Math.max(0, i - context); k <= Math.min(lines.length - 1, i + context); k++)
      if (changed[k]) return true;
    return false;
  });
  const out: string[] = [];
  let a = 1;
  let b = 1;
  let i = 0;
  while (i < lines.length) {
    if (!keep[i]) {
      if (lines[i][0] !== "+") a++;
      if (lines[i][0] !== "-") b++;
      i++;
      continue;
    }
    const start = i;
    const [a0, b0] = [a, b];
    while (i < lines.length && keep[i]) {
      if (lines[i][0] !== "+") a++;
      if (lines[i][0] !== "-") b++;
      i++;
    }
    out.push(`@@ -${a0},${a - a0} +${b0},${b - b0} @@`, ...lines.slice(start, i));
  }
  return out.join("\n");
}

/** What replacing the buffer `base` with the complete files `next` changes, file by file (missing = deleted). */
export function filesDiff(base: Record<string, string>, next: Record<string, string>): FileDiff[] {
  const out: FileDiff[] = [];
  for (const path of [...new Set([...Object.keys(base), ...Object.keys(next)])].sort()) {
    const before = base[path];
    const after = next[path];
    if (before === after) continue;
    const lines = lineDiff(before ?? "", after ?? "");
    out.push({
      path,
      status: before === undefined ? "added" : after === undefined ? "deleted" : "changed",
      added: lines.filter((l) => l[0] === "+").length,
      removed: lines.filter((l) => l[0] === "-").length,
      unified: hunks(lines),
    });
  }
  return out;
}
