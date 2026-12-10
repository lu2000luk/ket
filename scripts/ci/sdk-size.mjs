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
      "ui.ts",
      "tracing.ts",
      "tcf.ts",
    ],
    budget: 16 * KB,
  },
  // 21 §6.2: the lazy zero-config tracing chunk, loaded once the bootstrap enables it (cleanUrl is core's).
  {
    name: "+ tracing (lazy)",
    entry: "tracing.ts",
    without: ["autocapture/url.ts", "util.ts"],
    budget: 6 * KB,
  },
  // 06 §5.3: the IAB TCF v2 listener, lazy since the tracing loader joined the core.
  { name: "+ TCF listener (lazy)", entry: "tcf.ts", without: [], budget: 0.5 * KB },
  // 21 §6.2: `@ket/js/otel` for apps that already run OpenTelemetry JS (a separate entry, outside the core).
  {
    name: "+ otel bridge (@ket/js/otel)",
    entry: "otel.ts",
    without: ["tracing.ts"],
    budget: 2 * KB,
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
  // 19 §7.6: the custom UI loader (look.ts is shared with the widget chunks, the built-in banner is its fallback).
  {
    name: "+ UI loader (lazy)",
    entry: "ui.ts",
    without: ["feedback-widget.ts"],
    external: ["@ket/ui/look", "@ket/ui/consent-banner"],
    budget: 4.5 * KB,
  },
  // The kit runtime chunk the server compiles into every runtime family (its render adapter is the family's).
  {
    name: "+ UI kit runtime (lazy, shared)",
    entry: "../../../server/priv/ui_kit/ket-ui-kit/runtime.js",
    without: [],
    external: ["@ket/ui-kit/render"],
    budget: 5 * KB,
  },
  // The shared runtime families (19 §7.4) as the UI compiler links them; Preact resolves from the image's vendor
  // directory (deploy/docker/ui-vendor after `npm ci`), so the line is skipped where it is not installed.
  {
    name: "+ Preact runtime (lazy, shared)",
    contents:
      'export * from "preact";export * from "preact/hooks";export { default as compat } from "preact/compat";export { jsx, jsxs } from "preact/jsx-runtime";',
    resolveDir: join(PKG, "../../deploy/docker/ui-vendor"),
    optional: true,
    budget: 6 * KB,
  },
  {
    name: "+ React runtime (lazy, opt-in)",
    contents:
      'export * from "react";export { createRoot } from "react-dom/client";export { jsx, jsxs } from "react/jsx-runtime";',
    resolveDir: join(PKG, "../sdk-react"),
    optional: true,
    budget: 70 * KB,
  },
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

async function gzSize(entry, without, external = [], stdin) {
  const r = await esbuild.build({
    ...(stdin ? { stdin: { ...stdin, loader: "js" } } : { entryPoints: [join(SRC, entry)] }),
    define: { "process.env.NODE_ENV": '"production"' },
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
for (const {
  name,
  entry,
  without = [],
  external,
  budget,
  contents,
  resolveDir,
  optional,
} of BUDGETS) {
  let gz;
  try {
    gz = await gzSize(entry, without, external, contents ? { contents, resolveDir } : undefined);
  } catch (e) {
    if (!optional) throw e;
    console.log(`skip ${name}: not installed here (${String(e.message).split(/\r?\n/)[0]})`);
    continue;
  }
  const ok = gz <= budget;
  failed ||= !ok;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}: ${gz} B gz, budget ${budget} B (02 §14.4)`);
}
process.exit(failed ? 1 : 0);
