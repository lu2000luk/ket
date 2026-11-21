// ch-row-policy (01 §3.4, 06 §5.6.2, spike S3): every `ket.*` table in the CH migrations has a
// `-- ket:sql_exposed: true|false` and a `-- ket:dsr subject_columns=…|exempt=…` header; every SQL-editor view
// template (per-env DEFINER views) filters each base table it reads with the literal `env_id = toUUID('{env_id}')`.
// The header is the comment block directly above its CREATE TABLE. `{database}` is the migration template for `ket`.
import { existsSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { rel, run, walk } from "./lib.mjs";

const TABLE = /^[ \t]*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:ket|\{database\})\.(\w+)/gim;
const BASE_READ = /\b(?:FROM|JOIN)\s+(?:ket|\{database\})\.\w+/gi;
const ENV_FILTER = /\benv_id\s*=\s*toUUID\('\{env_id\}'\)/g;
const VIEW_DIRS = ["server/priv/ch/sql_views", "server/test/support/ch_s3/env.sql"];

export function checkRowPolicy(root, dir = join(root, "server/priv/ch/migrations")) {
  const errors = [];
  for (const file of walk(dir, ".sql")) {
    const sql = readFileSync(file, "utf8");
    const lines = sql.split(/\r?\n/);
    for (const m of sql.matchAll(TABLE)) {
      const row = sql.slice(0, m.index).split("\n").length; // 1-based line of CREATE
      const header = [];
      for (let i = row - 2; i >= 0 && /^\s*--/.test(lines[i]); i--) header.push(lines[i]);
      const h = header.join("\n");
      const where = `${rel(root, file)}:${row} ket.${m[1]}`;
      if (!/--\s*ket:dsr\s+(?:subject_columns=\S+|exempt=\S+)/.test(h))
        errors.push(`${where}: missing "-- ket:dsr subject_columns=…|exempt=…" header`);
      const exposed = /--\s*ket:sql_exposed:\s*(true|false)/.exec(h)?.[1];
      if (exposed === undefined)
        errors.push(`${where}: missing "-- ket:sql_exposed: true|false" header`);
    }
  }
  return errors;
}

export function checkViews(root, dirs = VIEW_DIRS.map((d) => join(root, d))) {
  const errors = [];
  for (const dir of dirs) {
    if (!existsSync(dir)) continue;
    for (const file of statSync(dir).isDirectory() ? walk(dir, ".sql") : [dir]) {
      const sql = readFileSync(file, "utf8")
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/--.*$/gm, "");
      for (const stmt of sql.split(";")) {
        const name =
          /CREATE\s+(?:OR\s+REPLACE\s+)?VIEW\s+(?:IF\s+NOT\s+EXISTS\s+)?([\w.{}]+)/i.exec(
            stmt,
          )?.[1];
        if (!name) continue;
        const reads = (stmt.match(BASE_READ) ?? []).length;
        const filters = (stmt.match(ENV_FILTER) ?? []).length;
        // shortcut: counts, not scopes; a filter in the wrong subquery passes, the S3 isolation test is the backstop
        if (filters < reads)
          errors.push(
            `${rel(root, file)} view ${name}: reads ${reads} base table(s) but has ${filters} literal "env_id = toUUID('{env_id}')" filter(s)`,
          );
      }
    }
  }
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const root = resolve(process.argv[2] ?? ".");
  run("ch-row-policy", [...checkRowPolicy(root), ...checkViews(root)]);
}
