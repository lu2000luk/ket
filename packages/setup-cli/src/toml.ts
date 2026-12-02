// The TOML subset bill.toml needs (11 §12.4): tables, inline tables, strings, integers, booleans, arrays of strings,
// comments. Anything else is an error with line and column.

export type TomlValue = string | number | boolean | string[] | { [k: string]: TomlValue };
export type TomlTable = { [k: string]: TomlValue };

export class TomlError extends Error {}

const BARE = /[A-Za-z0-9_-]/;

export function parseToml(text: string): TomlTable {
  const root: TomlTable = {};
  const tables = new Set<string>();
  let current = root;
  const lines = text.split(/\r?\n/);
  for (let ln = 0; ln < lines.length; ln++) {
    const src = lines[ln];
    let i = 0;
    const fail = (msg: string): never => {
      throw new TomlError(`line ${ln + 1}, column ${i + 1}: ${msg}`);
    };
    const ws = (): void => {
      while (src[i] === " " || src[i] === "\t") i++;
    };
    const end = (): void => {
      ws();
      if (i < src.length && src[i] !== "#") fail(`unexpected ${JSON.stringify(src[i])}`);
    };
    const key = (): string => {
      ws();
      if (src[i] === '"' || src[i] === "'") return str();
      const start = i;
      while (i < src.length && BARE.test(src[i])) i++;
      if (i === start) fail("expected a key");
      return src.slice(start, i);
    };
    const str = (): string => {
      const q = src[i++];
      let out = "";
      for (;;) {
        if (i >= src.length) fail("unterminated string");
        const c = src[i++];
        if (c === q) return out;
        if (c.charCodeAt(0) < 0x20 && c !== "\t") fail("control character in a string");
        if (c !== "\\" || q === "'") {
          out += c;
          continue;
        }
        const e = src[i++];
        const simple: Record<string, string> = {
          '"': '"',
          "\\": "\\",
          n: "\n",
          t: "\t",
          r: "\r",
          b: "\b",
          f: "\f",
        };
        if (e in simple) out += simple[e];
        else if (e === "u" && /^[0-9A-Fa-f]{4}$/.test(src.slice(i, i + 4))) {
          out += String.fromCharCode(Number.parseInt(src.slice(i, i + 4), 16));
          i += 4;
        } else fail(`unsupported escape \\${e ?? ""}`);
      }
    };
    const value = (inline: boolean): TomlValue => {
      ws();
      const c = src[i];
      if (c === '"' || c === "'") return str();
      if (c === "[") {
        i++;
        const arr: string[] = [];
        for (;;) {
          ws();
          if (src[i] === "]") {
            i++;
            return arr;
          }
          if (src[i] !== '"' && src[i] !== "'") fail("arrays hold strings only");
          arr.push(str());
          ws();
          if (src[i] === ",") i++;
          else if (src[i] !== "]") fail("expected , or ]");
        }
      }
      if (c === "{") {
        if (inline) fail("nested inline tables are not supported");
        i++;
        const t: TomlTable = {};
        ws();
        if (src[i] === "}") {
          i++;
          return t;
        }
        for (;;) {
          const k = key();
          ws();
          if (src[i++] !== "=") fail("expected =");
          if (k in t) fail(`duplicate key ${k}`);
          t[k] = value(true);
          ws();
          if (src[i] === "}") {
            i++;
            return t;
          }
          if (src[i++] !== ",") fail("expected , or }");
        }
      }
      const m = /^(true|false|[+-]?(0|[1-9](_?[0-9])*))(?=[\s,}#\]]|$)/.exec(src.slice(i));
      if (!m) return fail("expected a string, integer, boolean, array or inline table");
      i += m[0].length;
      if (m[1] === "true" || m[1] === "false") return m[1] === "true";
      const n = Number(m[1].replaceAll("_", ""));
      if (!Number.isSafeInteger(n)) fail("integer out of range");
      return n;
    };

    ws();
    if (i >= src.length || src[i] === "#") continue;
    if (src[i] === "[") {
      i++;
      if (src[i] === "[") fail("arrays of tables are not supported");
      const name = key();
      ws();
      if (src[i] === ".") fail("dotted table names are not supported");
      if (src[i++] !== "]") fail("expected ]");
      end();
      if (tables.has(name) || name in root) fail(`table [${name}] defined twice`);
      tables.add(name);
      current = {};
      root[name] = current;
      continue;
    }
    const k = key();
    ws();
    if (src[i] === ".") fail("dotted keys are not supported");
    if (src[i++] !== "=") fail("expected =");
    if (k in current) fail(`duplicate key ${k}`);
    current[k] = value(false);
    end();
  }
  return root;
}

/** A TOML basic string (JSON's escapes are valid TOML escapes). */
export const tomlString = (s: string): string => JSON.stringify(s);

/** A bare key when possible, else quoted. */
export const tomlKey = (k: string): string => (/^[A-Za-z0-9_-]+$/.test(k) ? k : tomlString(k));
