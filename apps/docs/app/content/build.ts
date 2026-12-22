// Build step 2 of 30 §5.1 for one version: the committed sources → `.data/<version>/` (site index, one JSON per page
// with its HTML, TOC and markdown twin) plus the files pages reference, copied under `public/_files/`. Never calls
// `mix`: every input is a committed file. Content problems (broken links or anchors, bad metadata, unknown `tryit`
// targets, alias clashes) are collected and fail the build together.
import {
  cpSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { siteBase } from "../base.ts";
import { makeHighlighter } from "./highlight.ts";
import { hrefOf, type LinkEnv, resolveLink, twinPath } from "./links.ts";
import { buildLlms } from "./llms.ts";
import { type Rendered, renderMarkdown } from "./markdown.ts";
import { type OpDescribe, opsDescribe } from "./mcp-data.ts";
import { buildNav } from "./nav.ts";
import { loadReference, refKind, renderReference } from "./reference.ts";
import { buildIndex } from "./search.ts";
import { searchDocs } from "./search-index.ts";
import type { SearchDoc } from "./search-kinds.ts";
import { splitSections } from "./sections.ts";
import { editSource } from "./source.ts";
import { isGenerated, listDocs, type Meta, parseMeta, pathOf } from "./tree.ts";
import type { PageData, PageMeta, Site } from "./types.ts";

export interface BuildOptions {
  /** the repository root (links outside `docs/` resolve against it) */
  repoRoot: string;
  /** default `<repoRoot>/docs` */
  docsDir?: string;
  /** `DOCS_BASE`; default `/docs` */
  base?: string;
  /** `DOCS_REPO_URL`: `https://github.com/<owner>/ket`; links into the repo need it */
  repoUrl?: string | null;
  /** the ref repository links name; default `HEAD` */
  ref?: string;
  /** `DOCS_PUBLIC_URL`: makes the twins' links absolute; default root-relative */
  publicUrl?: string;
  version?: string;
  /** OpenAPI document for `tryit op=` checks; default `server/priv/openapi/ket.json` when present */
  openapi?: string | null;
  /** hook catalog for `tryit hook=` checks and the hook page; default `packages/script-types/hooks.json` */
  hooks?: string | null;
  /** the reference data of 30 §5.2 (#601); default `<docsDir>/reference/data` */
  referenceData?: string;
  /** the version's label (`1.4`, `next`, "") and URL prefix below `DOCS_BASE` (`v/1.2`; 30 §11.1) */
  label?: string;
  prefix?: string;
  /** the repository's files when the sources are a `git archive` extract: links outside `docs/` check against it */
  repoFiles?: Set<string> | null;
  /** repo path → date of the newest commit touching it (30 §11.2); absent on shallow builds */
  updated?: Map<string, string> | null;
  /** Op name → its module's file, for the edit links of generated Op pages (30 §11.3) */
  opModules?: Map<string, string> | null;
}

export interface Built {
  site: Site;
  pages: PageData[];
  /** section bodies the large pages load after the document: file below the version's base → bodies */
  sections: Record<string, string[]>;
  /** repo-relative files the pages reference */
  assets: string[];
  /** the search index's documents (30 §9) */
  search: SearchDoc[];
  /** `llms.txt` and the `llms-full.txt` files by site-relative path (30 §10.2) */
  llms: Record<string, string>;
  /** the MCP's `ops_describe` and `docs_script_api` data (30 §10.1) */
  ops: Record<string, OpDescribe>;
  script: Record<string, unknown>;
  errors: string[];
}

const FENCE_LANG = /^\s*(?:`{3,}|~{3,})\s*([\w+#.-]*)/gm;

export async function buildSite(opts: BuildOptions): Promise<Built> {
  const repoRoot = opts.repoRoot;
  const docsDir = opts.docsDir ?? join(repoRoot, "docs");
  const base = siteBase(opts.base);
  const files = listDocs(docsDir);
  const texts = new Map(files.map((f) => [f, readFileSync(join(docsDir, f), "utf8")]));
  const errors: string[] = [];

  const metas = new Map<string, Meta>();
  for (const f of files) {
    try {
      metas.set(f, parseMeta(texts.get(f) ?? "", f));
    } catch (e) {
      errors.push((e as Error).message);
      metas.set(f, { aliases: [], order: null, hidden: false });
    }
  }

  const langs = new Set<string>();
  let tryit = false;
  for (const t of texts.values())
    for (const m of t.matchAll(FENCE_LANG)) {
      const l = m[1].toLowerCase();
      if (l === "tryit") tryit = true;
      else if (l) langs.add(l);
    }
  langs.add("json").add("ts").add("bash");

  // docs/ may live outside the repo root in tests: map `docs/…` there
  const abs = (repoRel: string) =>
    repoRel === "docs" || repoRel.startsWith("docs/")
      ? join(docsDir, repoRel.slice("docs".length))
      : join(repoRoot, repoRel);
  const repoFiles = opts.repoFiles ?? null;
  const repoDirs = new Set<string>();
  for (const f of repoFiles ?? [])
    for (let d = dirname(f); d !== "." && !repoDirs.has(d); d = dirname(d)) repoDirs.add(d);
  const inDocs = (r: string) => r === "docs" || r.startsWith("docs/");
  const exists = (r: string) =>
    repoFiles && !inDocs(r) ? repoFiles.has(r) || repoDirs.has(r) : existsSync(abs(r));
  const isDir = (r: string) =>
    repoFiles && !inDocs(r)
      ? repoDirs.has(r)
      : existsSync(abs(r)) && statSync(abs(r)).isDirectory();
  const linkEnv: LinkEnv = {
    base,
    pages: new Set(files),
    exists,
    isDir,
    repoUrl: opts.repoUrl || null,
    ref: opts.ref || "HEAD",
  };

  const openapi =
    opts.openapi === undefined ? join(repoRoot, "server/priv/openapi/ket.json") : opts.openapi;
  const hooksFile =
    opts.hooks === undefined ? join(repoRoot, "packages/script-types/hooks.json") : opts.hooks;
  let validOp: ((id: string) => boolean) | undefined;
  let validHook: ((id: string) => boolean) | undefined;
  if (tryit && openapi && existsSync(openapi)) {
    const ops = new Set<string>();
    const doc = JSON.parse(readFileSync(openapi, "utf8")) as {
      paths?: Record<string, Record<string, { operationId?: string }>>;
    };
    for (const item of Object.values(doc.paths ?? {}))
      for (const op of Object.values(item)) if (op?.operationId) ops.add(op.operationId);
    validOp = (id) => ops.has(id);
  }
  if (tryit && hooksFile && existsSync(hooksFile)) {
    const cat = JSON.parse(readFileSync(hooksFile, "utf8")) as { families?: { id: string }[] };
    const ids = new Set((cat.families ?? []).map((f) => f.id));
    // `<family>[.background][:<key>]`
    validHook = (id) => ids.has(id.split(":")[0].replace(/\.background$/, ""));
  }

  const highlighter = await makeHighlighter(langs);
  const env = { ...linkEnv, highlighter, validOp, validHook };
  const rendered = new Map<string, Rendered>();
  for (const f of files) {
    const r = await renderMarkdown(f, texts.get(f) ?? "", env);
    rendered.set(f, r);
    errors.push(...r.errors);
  }
  // reference page kinds (30 §6.3): rich HTML from the reference data replaces the generated markdown's
  const ref = loadReference(
    openapi && existsSync(openapi) ? openapi : null,
    opts.referenceData ?? join(docsDir, "reference", "data"),
    hooksFile && existsSync(hooksFile) ? hooksFile : null,
  );
  for (const f of files) {
    const kind = refKind(f);
    const r = rendered.get(f);
    if (!kind || !r) continue;
    const out = await renderReference(kind, f, texts.get(f) ?? "", ref, env);
    if (!out) continue;
    r.html = out.html;
    r.toc = out.toc;
    r.anchors = new Set(out.anchors);
  }
  for (const [f, r] of rendered)
    for (const l of r.links) {
      if (!l.hash) continue;
      let want: string;
      try {
        want = decodeURIComponent(l.hash).toLowerCase();
      } catch {
        want = l.hash.toLowerCase();
      }
      if (!rendered.get(l.file)?.anchors.has(want))
        errors.push(`${f}: link ${l.raw}: no such anchor`);
    }

  const aliases: Record<string, string> = {};
  const paths = new Set(files.map(pathOf));
  for (const [f, m] of metas)
    for (const a of m.aliases) {
      if (paths.has(a)) errors.push(`${f}: alias "${a}" is an existing page`);
      else if (aliases[a] !== undefined && aliases[a] !== pathOf(f))
        errors.push(`${f}: alias "${a}" is also an alias of "${aliases[a]}"`);
      else aliases[a] = pathOf(f);
    }

  const resolvePage = (from: string, href: string) => {
    const r = resolveLink(from, href, linkEnv);
    return r.kind === "page" ? r.file : null;
  };
  const navOut = buildNav({
    files,
    text: (f) => texts.get(f) ?? "",
    title: (f) => rendered.get(f)?.title ?? f,
    order: (f) => metas.get(f)?.order ?? null,
    hidden: (f) => metas.get(f)?.hidden ?? false,
    resolve: resolvePage,
  });

  const site: Site = {
    version: opts.version ?? "latest",
    label: opts.label ?? "",
    prefix: opts.prefix ?? "",
    ref: opts.ref || "HEAD",
    base,
    tabs: navOut.tabs,
    nav: navOut.nav,
    order: navOut.order,
    pages: {},
    aliases,
  };
  const pages: PageData[] = [];
  const sections: Built["sections"] = {};
  const assets = new Set<string>();
  for (const f of files) {
    const r = rendered.get(f) as Rendered;
    for (const a of r.assets) assets.add(a);
    const text = texts.get(f) ?? "";
    const meta: PageMeta = {
      path: pathOf(f),
      file: f,
      title: r.title,
      description: r.description,
      tab: navOut.tabOf.get(f) ?? null,
      generated: isGenerated(text),
      hidden: metas.get(f)?.hidden ?? false,
    };
    site.pages[meta.path] = meta;
    const updated = opts.updated?.get(`docs/${f}`);
    if (updated) meta.updated = updated;
    const split = splitSections(r.html, base, meta.path);
    if (split.sections) sections[split.sections.file] = split.sections.bodies;
    pages.push({
      ...meta,
      html: split.html,
      short: split.short,
      toc: r.toc,
      source: editSource(f, text, opts.opModules ?? new Map(), exists),
      md: twinMarkdown(f, text, linkEnv, opts.publicUrl ?? ""),
    });
  }
  const llms = buildLlms(site, pages, opts.publicUrl ?? "");
  site.llms = Object.keys(llms);
  return {
    site,
    pages,
    sections,
    assets: [...assets].sort(),
    search: searchDocs(pages, ref),
    llms,
    ops: opsDescribe(ref),
    script: ref.script,
    errors,
  };
}

/** Writes a build: `<outDir>/site.json`, `<outDir>/search.json` (the serialized index), `<outDir>/pages/<path>.json`
 * (home: `index.json`), `<outDir>/llms/<file>`, `<outDir>/ops.json` and `<outDir>/script-api.json` (the MCP's data),
 * the referenced files under `<filesDir>/<repo path>`, and the large pages' `_sections/` beside it. All three
 * directories are replaced. */
export function writeSite(
  built: Built,
  outDir: string,
  filesDir: string,
  repoRoot: string,
  docsDir = join(repoRoot, "docs"),
) {
  rmSync(outDir, { recursive: true, force: true });
  rmSync(filesDir, { recursive: true, force: true });
  rmSync(join(dirname(filesDir), "_sections"), { recursive: true, force: true });
  mkdirSync(join(outDir, "pages"), { recursive: true });
  writeFileSync(join(outDir, "site.json"), JSON.stringify(built.site));
  writeFileSync(join(outDir, "search.json"), buildIndex(built.search));
  writeFileSync(join(outDir, "ops.json"), JSON.stringify(built.ops));
  writeFileSync(join(outDir, "script-api.json"), JSON.stringify(built.script));
  for (const [name, text] of Object.entries(built.llms)) {
    const file = join(outDir, "llms", name);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, text);
  }
  for (const p of built.pages) {
    const file = join(outDir, "pages", `${p.path || "index"}.json`);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, JSON.stringify(p));
  }
  for (const [name, bodies] of Object.entries(built.sections)) {
    const file = join(dirname(filesDir), name);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, JSON.stringify(bodies));
  }
  for (const a of built.assets) {
    const src = a.startsWith("docs/") ? join(docsDir, a.slice("docs/".length)) : join(repoRoot, a);
    const dest = join(filesDir, a);
    mkdirSync(dirname(dest), { recursive: true });
    cpSync(src, dest);
  }
}

const TWIN_FENCE = /^\s*(`{3,}|~{3,})/;

/** The markdown twin (30 §10.3): the source minus its `ket:` metadata line, relative links made absolute (pages to
 * their twins, files and repo links as on the site; inline code and fences untouched). */
export function twinMarkdown(file: string, text: string, env: LinkEnv, publicUrl: string): string {
  const origin = publicUrl.replace(/\/$/, "");
  const rewrite = (href: string) => {
    const r = resolveLink(file, href, env);
    if (r.kind === "external" || r.kind === "anchor" || r.kind === "broken") return href;
    if (r.kind === "page")
      return origin + twinPath(env.base, pathOf(r.file)) + (r.hash ? `#${r.hash}` : "");
    const h = hrefOf(r, env);
    return h === null ? href : h.startsWith("/") ? origin + h : h;
  };
  const lines = text.split(/\r?\n/);
  if (/^\s*<!--\s*ket:/.test(lines[0] ?? "")) lines.shift();
  let fence: string | null = null;
  return lines
    .map((line) => {
      const m = TWIN_FENCE.exec(line);
      if (m && !fence) {
        fence = m[1];
        return line;
      }
      if (
        m &&
        fence &&
        m[1][0] === fence[0] &&
        m[1].length >= fence.length &&
        !line.slice(m[0].length).trim()
      ) {
        fence = null;
        return line;
      }
      if (fence) return line;
      return line
        .split(/(`+[^`]*`+)/)
        .map((part, i) =>
          i % 2
            ? part
            : part
                .replace(/(\]\(\s*)(<[^>]+>|[^)\s]+)/g, (_, open: string, t: string) =>
                  t.startsWith("<") ? `${open}<${rewrite(t.slice(1, -1))}>` : open + rewrite(t),
                )
                .replace(
                  /^(\s*\[[^\]]+\]:\s*)(\S+)/,
                  (_, open: string, t: string) => open + rewrite(t),
                ),
        )
        .join("");
    })
    .join("\n");
}
