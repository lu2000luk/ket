// Build steps 1 and 2 (30 §5.1) as a function: the versions to build (versions-git.ts), then each version's sources →
// `<app>/.data/<key>/` and `<app>/public/[<prefix>/]_files/` and `_sections/`. Writes `.data/versions.json` (the manifest),
// `public/_search/<key>.json` per version, and the alias redirects of every version as `public/_redirects`
// (Cloudflare Pages, Netlify) and `.data/redirects.json` (other writers). The checkout's content problems fail the
// build; an archived version's are warnings (its content is released and the renderer is today's).
import { cpSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { siteBase, sitePath } from "../base.ts";
import { buildMock, writeMock } from "../mock/build.ts";
import { buildTryit, writeTryit } from "../tryit/build.ts";
import { buildSite, writeSite } from "./build.ts";
import type { Version } from "./versions.ts";
import { extract, lastUpdated, readOpModules, resolveVersions, treeFiles } from "./versions-git.ts";

/** Returns the versions and the checkout's problems (none: the data was written). */
export async function buildData(opts: {
  repoRoot: string;
  /** the `apps/docs` directory (or a test's stand-in) */
  app: string;
  env?: Record<string, string | undefined>;
  log?: Pick<Console, "log" | "warn">;
}): Promise<{ versions: Version[]; errors: string[] }> {
  const { repoRoot, app, env = process.env, log = console } = opts;
  const base = siteBase(env.DOCS_BASE);
  const { versions, note } = resolveVersions(repoRoot, env);
  if (note) log.log(`docs versions: ${note}`);
  for (const dir of [
    ".data",
    ".versions",
    "public/_search",
    "public/_files",
    "public/_sections",
    "public/v",
    "public/next",
    // an earlier target's output (#607): a stale build stalled the next prerender
    "build",
    ".vercel",
    ".netlify",
  ])
    rmSync(join(app, dir), { recursive: true, force: true });
  mkdirSync(join(app, "public", "_search"), { recursive: true });

  const redirects: { from: string; to: string }[] = [];
  const errors: string[] = [];
  try {
    for (const v of versions) {
      let root = repoRoot;
      let repoFiles: Set<string> | null = null;
      if (!v.checkout) {
        root = join(app, ".versions", v.key);
        repoFiles = treeFiles(repoRoot, v.commit);
        extract(repoRoot, v.commit, root, repoFiles);
      }
      const vbase = siteBase(sitePath(base, v.prefix));
      const built = await buildSite({
        repoRoot: root,
        base: vbase,
        repoUrl: env.DOCS_REPO_URL || null,
        ref: (v.checkout && env.DOCS_REF) || v.ref || "HEAD",
        publicUrl: env.DOCS_PUBLIC_URL || "",
        version: v.key,
        label: v.version,
        prefix: v.prefix,
        repoFiles,
        updated: lastUpdated(repoRoot, v.commit),
        opModules: readOpModules(root),
      });
      if (built.errors.length) {
        if (v.checkout) errors.push(...built.errors);
        else
          log.warn(
            `${built.errors.join("\n")}\ndocs data ${v.key}: ${built.errors.length} problem(s)`,
          );
      }
      const out = join(app, ".data", v.key);
      writeSite(
        built,
        out,
        join(app, "public", ...(v.prefix ? v.prefix.split("/") : []), "_files"),
        root,
      );
      // the dialog loads the index as a static file on every target (30 §9)
      cpSync(join(out, "search.json"), join(app, "public", "_search", `${v.key}.json`));
      // the try-it mock (30 §8): per-tag specs, standalone validators and MCP toolsets, read by the worker; then the
      // script, hook, webhook and env panels (30 §8.6–§8.8). A released version without these sources gets none.
      let mockOps = 0;
      try {
        const mock = buildMock(
          join(root, "server", "priv", "openapi", "ket.json"),
          join(root, "docs", "reference", "data"),
          v.key,
        );
        writeMock(mock, join(out, "mock"));
        writeTryit(buildTryit(root), join(out, "tryit"));
        mockOps = mock.index.routes.length;
      } catch (e) {
        if (v.checkout) throw e;
        log.warn(`docs data ${v.key}: no try-it data (${(e as Error).message})`);
      }
      for (const [from, to] of Object.entries(built.site.aliases))
        redirects.push({ from: sitePath(vbase, from), to: sitePath(vbase, to) });
      log.log(
        `docs data ${v.key}${v.version ? ` (${v.version}, ${v.ref})` : ""}: ${built.pages.length} pages, ${built.site.tabs.length} tabs, ${built.assets.length} files, ${built.search.length} search entries, ${mockOps} mock Ops`,
      );
    }
  } finally {
    rmSync(join(app, ".versions"), { recursive: true, force: true });
  }
  if (errors.length) return { versions, errors };
  writeFileSync(join(app, ".data", "versions.json"), JSON.stringify(versions));
  writeFileSync(join(app, ".data", "redirects.json"), JSON.stringify(redirects));
  writeFileSync(
    join(app, "public", "_redirects"),
    redirects.map((r) => `${r.from} ${r.to} 301\n`).join(""),
  );
  return { versions, errors };
}
