// Build steps 1 and 2 (30 §5.1): versions and each version's data (app/content/build-data.ts), before `react-router build`
// prerenders from them. Env: DOCS_BASE (/docs), DOCS_REPO_URL, DOCS_REF, DOCS_PUBLIC_URL, DOCS_VERSIONS
// (all-current-major; latest, all, next, checkout, x.y), DOCS_NEXT_REF (master), DOCS_VERSION (the label of a
// checkout-only build), DOCS_REPO_ROOT (default: this repository). With the `bundles` switch on (DOCS_FEATURE_BUNDLES)
// also public/bundles/ from the checkout (30 §14.3): DOCS_BUNDLE_VERSION (default the server's x.y), DOCS_COMMIT
// (default git HEAD). Fails (exit 1) listing every broken link, anchor, alias or `tryit` target of the checkout's version.
//   node scripts/data.mjs
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildData } from "../app/content/build-data.ts";
import { buildBundle, bundleVersion, writeBundle } from "../app/content/bundle.ts";
import { readFeatures } from "../app/features.ts";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = resolve(process.env.DOCS_REPO_ROOT || resolve(app, "../.."));
const started = Date.now();
const { versions, errors } = await buildData({ repoRoot, app });
if (errors.length) {
  console.error(errors.join("\n"));
  console.error(`docs data: ${errors.length} problem(s)`);
  process.exit(1);
}
const bundles = join(app, "public", "bundles");
rmSync(bundles, { recursive: true, force: true });
const checkout = versions.find((v) => v.checkout);
if (checkout && readFeatures(process.env).bundles) {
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
  const llms = join(app, ".data", checkout.key, "llms", "llms.txt");
  const bundle = buildBundle({
    docsDir: join(repoRoot, "docs"),
    version: bundleVersion(repoRoot, process.env),
    commit,
    extra: { "llms.txt": existsSync(llms) ? readFileSync(llms, "utf8") : "" },
  });
  writeBundle(bundles, bundle);
  if (bundle.skipped.length)
    console.warn(`docs bundle: left out (over 512 KB): ${bundle.skipped.join(", ")}`);
}
console.log(`docs data: ${versions.length} version(s), ${Date.now() - started} ms`);
