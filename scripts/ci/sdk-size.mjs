// Gzipped size budgets for the browser SDK (02 §14.4, 01 P26). Reads built output only; build first.
// Only the core budget is listed: the other §14.4 entries (autocapture, flags, web vitals, lazy chunks)
// are not separate build outputs yet. tsc emits unbundled modules, so the core is every dist .js gzipped together.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

const DIST = join(dirname(fileURLToPath(import.meta.url)), "../../packages/sdk-js/dist");
const KB = 1024;
const BUDGETS = [{ name: "@ket/js core", budget: 12 * KB, ref: "02 §14.4 / 01 P26" }];

function jsFiles(dir) {
  return readdirSync(dir, { withFileTypes: true })
    .flatMap((e) =>
      e.isDirectory()
        ? jsFiles(join(dir, e.name))
        : e.name.endsWith(".js")
          ? [join(dir, e.name)]
          : [],
    )
    .sort();
}

const files = jsFiles(DIST);
if (files.length === 0) {
  console.error(`no .js files in ${DIST}; run the sdk-js build first`);
  process.exit(1);
}
const raw = Buffer.concat(files.map((f) => readFileSync(f)));
const gz = gzipSync(raw, { level: 9 }).length;

let failed = false;
for (const { name, budget, ref } of BUDGETS) {
  const ok = gz <= budget;
  failed ||= !ok;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}: ${gz} B gz, budget ${budget} B (${ref})`);
}
process.exit(failed ? 1 : 0);
