// Gzipped size budgets for the browser SDK (02 §14.4, 01 P26): what a browser downloads, i.e. the
// sources bundled and minified with esbuild, then gzipped one output at a time.
// Each line bundles one entry with the modules of the other lines left out (external), so a part
// is counted once: core = index.ts without flags and the lazy autocapture chunk; autocapture =
// the lazy chunk without web vitals. @ket/wire must be built first (core bundles its encoder).
// Usage: node scripts/ci/sdk-size.mjs
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

const PKG = join(dirname(fileURLToPath(import.meta.url)), "../../packages/sdk-js");
const SRC = join(PKG, "src");
// esbuild is a devDependency of @ket/js, so resolve it from there.
const esbuild = createRequire(join(PKG, "package.json"))("esbuild");
const KB = 1024;

// Paths are relative to packages/sdk-js/src.
const BUDGETS = [
  {
    name: "@ket/js core (events, identity, queue, KPK encoder)",
    entry: "index.ts",
    // The lazy chunks (dynamic imports) are lines of their own.
    without: [
      "flags.ts",
      "autocapture/index.ts",
      "crash.ts",
      "computed.ts",
      "feedback.ts",
      "feedback-widget.ts",
      "surveys.ts",
      "in-app.ts",
    ],
    budget: 16 * KB,
  },
  { name: "+ flags", entry: "flags.ts", without: ["flags-stream.ts"], budget: 4 * KB },
  // 05 §6.4: the lazy client flag stream chunk, outside the 4 KB flags budget (F10).
  { name: "+ flags stream (lazy)", entry: "flags-stream.ts", without: [], budget: 1.5 * KB },
  {
    name: "+ autocapture lazy chunk (pageviews, clicks, forms, rage, heatmaps)",
    entry: "autocapture/index.ts",
    without: ["autocapture/vitals.ts"],
    budget: 4 * KB,
  },
  { name: "+ web vitals", entry: "autocapture/vitals.ts", without: [], budget: 2 * KB },
  // 02 §14.4: computed get + subscribe (fetch-streamed SSE, sharing the flag stream's reader).
  {
    name: "+ computed (lazy)",
    entry: "computed.ts",
    without: ["flags-stream.ts"],
    budget: 1.25 * KB,
  },
  // 06 §2.1: the crash module, lazy-split from the core (budget added to 02 §14.4).
  {
    name: "+ crash capture (lazy)",
    entry: "crash.ts",
    without: ["autocapture/url.ts"],
    budget: 4.5 * KB,
  },
  // 06 §5.3.5 / C-P28: the lazy consent banner element of @ket/ui (type-only imports of @ket/js).
  {
    name: "+ consent banner (lazy, @ket/ui)",
    entry: "../../ui/src/consent-banner/index.ts",
    without: [],
    budget: 8 * KB,
  },
  // 04 §13.2: the @ket/js/ai subpath, outside the core budget.
  { name: "+ ai ($ai_interaction capture)", entry: "ai.ts", without: [], budget: 2 * KB },
  // 06 §3.1: `ket.feedback.send`/`config` (lazy), and the widget chunk (@ket/ui, lazy) without the screenshot
  // library, which loads only when the user ticks "include screenshot". @ket/ui must be built first.
  {
    name: "+ feedback send (lazy)",
    entry: "feedback.ts",
    without: ["autocapture/url.ts"],
    budget: 2 * KB,
  },
  {
    name: "+ feedback widget (lazy, excluding the screenshot library)",
    entry: "feedback-widget.ts",
    without: [],
    external: ["modern-screenshot"],
    budget: 14 * KB,
  },
  // 06 §3.5: in-app surveys, the check plus the @ket/ui/survey renderer in one lazy chunk.
  { name: "+ surveys (lazy, @ket/ui)", entry: "surveys.ts", without: [], budget: 10 * KB },
  // 05 §11.6 / F10: the in-app renderer chunk (triggers, Shadow DOM renderer), the survey kind loading surveys.ts,
  // and the trigger micro-evaluator it imports, each with its own budget.
  {
    name: "+ in-app messages (lazy renderer)",
    entry: "in-app.ts",
    without: ["surveys.ts", "kir-lite.ts"],
    budget: 15 * KB,
  },
  { name: "+ in-app trigger micro-evaluator", entry: "kir-lite.ts", without: [], budget: 1.5 * KB },
];

const norm = (p) => p.replace(/\\/g, "/");

/** Marks the given src files external, so their bytes are not in this output. */
const leaveOut = (files) => ({
  name: "leave-out",
  setup(b) {
    const set = new Set(files.map((f) => norm(join(SRC, f))));
    b.onResolve({ filter: /^\./ }, (a) => {
      const p = norm(join(a.resolveDir, a.path));
      return set.has(p) ? { path: a.path, external: true } : undefined;
    });
  },
});

async function gzSize(entry, without, external = []) {
  const r = await esbuild.build({
    entryPoints: [join(SRC, entry)],
    bundle: true,
    minify: true,
    format: "esm",
    platform: "browser",
    target: "es2022",
    write: false,
    logLevel: "silent",
    external,
    plugins: [leaveOut(without)],
  });
  if (r.outputFiles.length !== 1) throw new Error(`${entry}: expected one output`);
  return gzipSync(r.outputFiles[0].contents, { level: 9 }).length;
}

let failed = false;
for (const { name, entry, without, external, budget } of BUDGETS) {
  const gz = await gzSize(entry, without, external);
  const ok = gz <= budget;
  failed ||= !ok;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}: ${gz} B gz, budget ${budget} B (02 §14.4)`);
}
process.exit(failed ? 1 : 0);
