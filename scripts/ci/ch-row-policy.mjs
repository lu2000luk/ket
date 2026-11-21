// ch-row-policy (01 §3.4, 06 §5.6.2): every `ket.*` table in the CH migrations has a `ket_sql_env` row policy
// or `-- ket:sql_exposed: false`; every table has a `-- ket:dsr subject_columns=…|exempt=…` header.
// The header is the comment block directly above its CREATE TABLE. `{database}` is the migration template for `ket`.
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { rel, run, walk } from "./lib.mjs";

const TABLE = /^[ \t]*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:ket|\{database\})\.(\w+)/gim;
const POLICY =
  /CREATE\s+ROW\s+POLICY\s+(?:IF\s+NOT\s+EXISTS\s+)?ket_sql_env\s+ON\s+(?:ket|\{database\})\.(\w+)/gi;

export function checkRowPolicy(root, dir = join(root, "server/priv/ch/migrations")) {
  const errors = [];
  for (const file of walk(dir, ".sql")) {
    const sql = readFileSync(file, "utf8");
    const lines = sql.split(/\r?\n/);
    const policies = new Set([...sql.matchAll(POLICY)].map((m) => m[1]));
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
      else if (exposed === "true" && !policies.has(m[1]))
        errors.push(`${where}: exposed but no ket_sql_env row policy in the migration`);
    }
  }
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("ch-row-policy", checkRowPolicy(resolve(process.argv[2] ?? ".")));
