// `.env.local` (03 §15.2: every entry is a secret of `ket dev --local`, by name): KEY=value lines, `#` comments, optional quotes, `export `.
import { existsSync, readFileSync } from "node:fs";

export function parseEnv(text: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const line of text.split(/\r?\n/)) {
    const m = /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_.-]*)\s*=\s*(.*?)\s*$/.exec(line);
    if (!m || line.trimStart().startsWith("#")) continue;
    let v = m[2];
    const q = v[0];
    if ((q === '"' || q === "'") && v.endsWith(q) && v.length >= 2) {
      v = v.slice(1, -1);
      if (q === '"') v = v.replace(/\n/g, "\n").replace(/\\"/g, '"');
    } else v = v.replace(/\s+#.*$/, "");
    out[m[1]] = v;
  }
  return out;
}

export const readEnv = (path: string): Record<string, string> =>
  existsSync(path) ? parseEnv(readFileSync(path, "utf8")) : {};
