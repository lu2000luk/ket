// S-D1: can TypeDoc + typedoc-plugin-markdown turn the script-types .d.ts into committed markdown that
// passes the `docs` CI rules (07 §7, 01 §11)? Checks: deterministic (two runs byte-identical, so
// `git diff --exit-code docs/reference` works), each file <= 100 KB, fenced blocks have a language,
// relative links resolve, doc comments and signatures survive.
//   node scripts/spikes/s-d1/run.mjs
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readdirSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

const here = import.meta.dirname;
const typedoc = resolve(here, "../../../node_modules/typedoc/bin/typedoc");

function generate() {
  const out = mkdtempSync(join(tmpdir(), "s-d1-"));
  const t0 = performance.now();
  execFileSync(
    process.execPath,
    [
      typedoc,
      "--entryPoints",
      "scripts/spikes/s-d1/index.d.ts", // posix relative: TypeDoc globs reject Windows separators
      "--plugin",
      "typedoc-plugin-markdown",
      "--out",
      out,
      "--readme",
      "none",
      "--hidePageHeader",
      "--hideBreadcrumbs",
      "--entryFileName",
      "index",
      "--disableSources",
      "--skipErrorChecking",
      "--logLevel",
      "Warn",
    ],
    { stdio: "inherit", cwd: join(here, "../../..") },
  );
  return { out, ms: performance.now() - t0 };
}

const walk = (d) =>
  readdirSync(d).flatMap((f) =>
    statSync(join(d, f)).isDirectory() ? walk(join(d, f)) : [join(d, f)],
  );
const digest = (dir) =>
  Object.fromEntries(
    walk(dir).map((f) => [
      f.slice(dir.length),
      createHash("sha256").update(readFileSync(f)).digest("hex"),
    ]),
  );

const a = generate();
const b = generate();
const da = digest(a.out);
const db = digest(b.out);
const files = walk(a.out);
const text = files.map((f) => [f, readFileSync(f, "utf8")]);

const result = {
  files: files.length,
  deterministic: JSON.stringify(da) === JSON.stringify(db),
  maxFileKB: Math.max(...text.map(([, t]) => Buffer.byteLength(t) / 1024)).toFixed(1),
  totalKB: (text.reduce((n, [, t]) => n + Buffer.byteLength(t), 0) / 1024).toFixed(1),
  untaggedFences: text.flatMap(([, t]) =>
    [...t.matchAll(/^```(.*)$/gm)].filter((m, i) => i % 2 === 0 && !m[1]),
  ).length,
  brokenLinks: text.flatMap(([f, t]) =>
    [...t.matchAll(/\]\(([^)#]+\.md)(#[^)]*)?\)/g)]
      .map((m) => resolve(dirname(f), m[1]))
      .filter((p) => !existsSync(p)),
  ).length,
  keepsDocComments: text.some(([, t]) => t.includes("Callable:") && t.includes("unknown_model")),
  keepsExample: text.some(([, t]) => t.includes("hooks.onRequest(async (ctx)")),
  keepsOverloadSig: text.some(([, t]) => t.includes("**ModelRegistry**(`alias`)")),
  genMs: Math.round(Math.min(a.ms, b.ms)),
};
console.table(result);
if (!result.deterministic || result.untaggedFences || result.brokenLinks) process.exit(1);
