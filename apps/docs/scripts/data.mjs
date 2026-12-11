// Build step 2 (30 §5.1): the repo's docs and data files → .data/<version>/ and public/_files/, before
// `react-router build` prerenders from them. Env: DOCS_BASE (/docs), DOCS_REPO_URL, DOCS_REF, DOCS_PUBLIC_URL; with the
// `bundles` switch on (DOCS_FEATURE_BUNDLES) also public/bundles/ (30 §14.3): DOCS_BUNDLE_VERSION (default the
// server's x.y), DOCS_COMMIT (default git HEAD).
// Fails (exit 1) listing every broken link, anchor, alias or `tryit` target.
//   node scripts/data.mjs
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildSite, writeSite } from "../app/content/build.ts";
import { buildBundle, bundleVersion, writeBundle } from "../app/content/bundle.ts";
import { readFeatures } from "../app/features.ts";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = resolve(app, "../..");
const started = Date.now();
const built = await buildSite({
  repoRoot,
  base: process.env.DOCS_BASE,
  repoUrl: process.env.DOCS_REPO_URL || null,
  ref: process.env.DOCS_REF || "HEAD",
  publicUrl: process.env.DOCS_PUBLIC_URL || "",
});
if (built.errors.length) {
  console.error(built.errors.join("\n"));
  console.error(`docs data: ${built.errors.length} problem(s)`);
  process.exit(1);
}
const out = join(app, ".data", built.site.version);
writeSite(built, out, join(app, "public", "_files"), repoRoot);
// the dialog loads the index as a static file on every target (30 §9)
mkdirSync(join(app, "public", "_search"), { recursive: true });
cpSync(join(out, "search.json"), join(app, "public", "_search", `${built.site.version}.json`));
const bundles = join(app, "public", "bundles");
rmSync(bundles, { recursive: true, force: true });
if (readFeatures(process.env).bundles) {
  let commit = process.env.DOCS_COMMIT?.trim();
  if (!commit) {
    try {
      commit = execFileSync("git", ["rev-parse", "--short=12", "HEAD"], { cwd: repoRoot })
        .toString()
        .trim();
    } catch {
      commit = "unknown";
    }
  }
  const bundle = buildBundle({
    docsDir: join(repoRoot, "docs"),
    version: bundleVersion(repoRoot, process.env),
    commit,
    extra: { "llms.txt": built.llms["llms.txt"] ?? "" },
  });
  writeBundle(bundles, bundle);
  if (bundle.skipped.length)
    console.warn(`docs bundle: left out (over 512 KB): ${bundle.skipped.join(", ")}`);
}
console.log(
  `docs data: ${built.pages.length} pages, ${built.site.tabs.length} tabs, ${built.assets.length} files, ${built.search.length} search entries, ${Date.now() - started} ms`,
);
