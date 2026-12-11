// Link resolution (30 §5.3): relative `.md` links stay working on GitHub and become site URLs here. A link to a
// missing file or anchor fails the build; links into `docs/plan`, `docs/spikes` or the rest of the repo point at the
// repository when `DOCS_REPO_URL` is set and lose their link otherwise.
import { posix } from "node:path";
import { sitePath } from "../base.ts";
import { pathOf } from "./tree.ts";

export interface LinkEnv {
  base: string;
  /** files (relative to `docs/`) that are site pages */
  pages: Set<string>;
  /** whether a repo-relative path exists (file or folder) */
  exists: (repoRel: string) => boolean;
  isDir: (repoRel: string) => boolean;
  /** `https://github.com/<owner>/ket` or null */
  repoUrl: string | null;
  /** branch, tag or commit for repository links */
  ref: string;
}

export type Resolved =
  | { kind: "external"; href: string }
  | { kind: "anchor"; hash: string }
  | { kind: "page"; file: string; hash: string }
  | { kind: "asset"; repoRel: string; hash: string }
  | { kind: "repo"; repoRel: string; hash: string }
  | { kind: "broken"; reason: string };

const SCHEME = /^[a-z][a-z0-9+.-]*:/i;
const SITE_ROOTS = ["plan/", "spikes/"];

/** Resolves `href` as written in `docs/<from>`. */
export function resolveLink(from: string, href: string, env: LinkEnv): Resolved {
  if (SCHEME.test(href))
    return /^(https?|mailto):/i.test(href)
      ? { kind: "external", href }
      : { kind: "broken", reason: "only http, https and mailto links" };
  if (href.startsWith("//")) return { kind: "external", href };
  const at = href.indexOf("#");
  const rawPath = at < 0 ? href : href.slice(0, at);
  const hash = at < 0 ? "" : href.slice(at + 1);
  if (!rawPath) return { kind: "anchor", hash };
  let p: string;
  try {
    p = decodeURIComponent(rawPath.split("?")[0]);
  } catch {
    return { kind: "broken", reason: "bad URL encoding" };
  }
  const repoRel = posix.normalize(
    p.startsWith("/") ? p.slice(1) : posix.join("docs", posix.dirname(from), p),
  );
  if (repoRel.startsWith("../") || repoRel === "..")
    return { kind: "broken", reason: "outside the repository" };
  const clean = repoRel.replace(/\/$/, "");
  if (clean.startsWith("docs/") || clean === "docs") {
    const inDocs = clean === "docs" ? "" : clean.slice("docs/".length);
    const onSite = !SITE_ROOTS.some((r) => inDocs.startsWith(r) || `${inDocs}/` === r);
    if (onSite) {
      if (env.pages.has(inDocs)) return { kind: "page", file: inDocs, hash };
      const readme = inDocs ? `${inDocs}/README.md` : "README.md";
      if (env.isDir(clean) && env.pages.has(readme)) return { kind: "page", file: readme, hash };
      if (inDocs.endsWith(".md")) return { kind: "broken", reason: "no such page" };
      if (env.exists(clean) && !env.isDir(clean)) return { kind: "asset", repoRel: clean, hash };
      return { kind: "broken", reason: "no such file" };
    }
  }
  if (!env.exists(clean)) return { kind: "broken", reason: "no such file" };
  return { kind: "repo", repoRel: clean, hash };
}

/** The href to write for a resolved link (null: drop the link, keep its text). */
export function hrefOf(r: Resolved, env: LinkEnv): string | null {
  const h = (hash: string) => (hash ? `#${hash}` : "");
  switch (r.kind) {
    case "external":
      return r.href;
    case "anchor":
      return h(r.hash);
    case "page":
      return sitePath(env.base, pathOf(r.file)) + h(r.hash);
    case "asset":
      return sitePath(env.base, `_files/${r.repoRel}`) + h(r.hash);
    case "repo":
      return env.repoUrl
        ? `${env.repoUrl.replace(/\/$/, "")}/blob/${env.ref}/${r.repoRel}${h(r.hash)}`
        : null;
    case "broken":
      return null;
  }
}

/** A page's markdown twin URL: `<base>/<path>.md`, the home page's is `<base>/index.md`. */
export function twinPath(base: string, path: string): string {
  return sitePath(base, `${path || "index"}.md`);
}
