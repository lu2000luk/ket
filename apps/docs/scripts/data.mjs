// Build steps 1 and 2 (30 §5.1): versions and each version's data (app/content/build-data.ts), before `react-router build`
// prerenders from them. Env: DOCS_BASE (/docs), DOCS_REPO_URL, DOCS_REF, DOCS_PUBLIC_URL, DOCS_VERSIONS
// (all-current-major; latest, all, next, checkout, x.y), DOCS_NEXT_REF (master), DOCS_VERSION (the label of a
// checkout-only build), DOCS_REPO_ROOT (default: this repository). Fails (exit 1) listing every broken link, anchor,
// alias or `tryit` target of the checkout's version.
//   node scripts/data.mjs
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildData } from "../app/content/build-data.ts";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = resolve(process.env.DOCS_REPO_ROOT || resolve(app, "../.."));
const started = Date.now();
const { versions, errors } = await buildData({ repoRoot, app });
if (errors.length) {
  console.error(errors.join("\n"));
  console.error(`docs data: ${errors.length} problem(s)`);
  process.exit(1);
}
console.log(`docs data: ${versions.length} version(s), ${Date.now() - started} ms`);
