// Build step 2 (30 §5.1): the repo's docs and data files → .data/<version>/ and public/_files/, before
// `react-router build` prerenders from them. Env: DOCS_BASE (/docs), DOCS_REPO_URL, DOCS_REF, DOCS_PUBLIC_URL.
// Fails (exit 1) listing every broken link, anchor, alias or `tryit` target.
//   node scripts/data.mjs
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildSite, writeSite } from "../app/content/build.ts";
import { buildMock, writeMock } from "../app/mock/build.ts";
import { buildTryit, writeTryit } from "../app/tryit/build.ts";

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
writeSite(built, join(app, ".data", built.site.version), join(app, "public", "_files"), repoRoot);
// the try-it mock (30 §8): per-tag specs, standalone validators and MCP toolsets, read by the worker
const mock = buildMock(
  join(repoRoot, "server", "priv", "openapi", "ket.json"),
  join(repoRoot, "docs", "reference", "data"),
  built.site.version,
);
writeMock(mock, join(app, ".data", built.site.version, "mock"));
// the script, hook, webhook and env panels (30 §8.6–§8.8)
writeTryit(buildTryit(repoRoot), join(app, ".data", built.site.version, "tryit"));
console.log(
  `docs data: ${built.pages.length} pages, ${built.site.tabs.length} tabs, ${built.assets.length} files, ${mock.index.routes.length} mock Ops, ${Date.now() - started} ms`,
);
