// The forge that holds a project's scripts, releases and debug files (14 §4-§8): its web addresses, the branch map
// and the types of the Ops around it.
import type { Schemas } from "@ket/api";
import type { Out } from "./scripts";

export type GitSource = NonNullable<Out<"git_source.get">["source"]>;
export type ForgePull = Schemas["ForgePullRequest"];
export type MoveOutput = Schemas["GitSourceMigrationOutput"];
export type Move = NonNullable<MoveOutput["migration"]>;
export type MovePlan = NonNullable<MoveOutput["plan"]>;
export type MapRow = NonNullable<GitSource["branch_map"]>[number];

const enc = (path: string) => path.split("/").map(encodeURIComponent).join("/");

type Place = Pick<GitSource, "kind" | "web_url" | "path_prefix">;

/** The repository's page; Data Center links to its file browser. */
const root = (s: Place) => s.web_url?.replace(/\/browse$/, "") ?? "";

/** The page of file (or folder) `path` at forge branch `branch`; null when the forge has no page Ket knows. */
export function forgeFileUrl(s: Place, branch: string, path: string, dir = false): string | null {
  if (!s.web_url) return null;
  const full = enc([s.path_prefix, path].filter(Boolean).join("/"));
  const at = enc(branch);
  const tail = full && `/${full}`;
  switch (s.kind) {
    case "github":
      return `${root(s)}/${dir ? "tree" : "blob"}/${at}${tail}`;
    case "gitlab":
      return `${root(s)}/-/${dir ? "tree" : "blob"}/${at}${tail}`;
    case "gitea":
    case "forgejo":
      return `${root(s)}/src/branch/${at}${tail}`;
    case "bitbucket":
      return `${root(s)}/src/${at}${tail}`;
    case "bitbucket_dc":
      return `${root(s)}/browse${tail}?at=${encodeURIComponent(`refs/heads/${branch}`)}`;
    default:
      return null;
  }
}

/** The page of commit `sha`. */
export function forgeCommitUrl(s: Place, sha: string): string | null {
  if (!s.web_url || !s.kind) return null;
  if (s.kind === "gitlab") return `${root(s)}/-/commit/${sha}`;
  return `${root(s)}/${s.kind.startsWith("bitbucket") ? "commits" : "commit"}/${sha}`;
}

/** The forge's branch behind branch `local` of Ket, once a sync or a write has seen it. */
export const forgeBranch = (s: GitSource | null | undefined, local: string) =>
  s?.mode === "forge" ? s.branches?.find((b) => b.local === local)?.forge : undefined;

const quote = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * Where a push to forge branch `branch` lands, by the first row that matches; null: nowhere. As the server decides
 * (Ket.GitSource.BranchMap.local/2): `$1` to `$9` are what the stars matched, a `local` row never reaches `env/`.
 */
export function mapTarget(rows: MapRow[], branch: string): { env?: string; local?: string } | null {
  for (const r of rows) {
    const got = new RegExp(`^${(r.forge ?? "").split("*").map(quote).join("(.+?)")}$`).exec(branch);
    if (!got) continue;
    const fill = (s?: string) => s?.replace(/\$(\d)/g, (_, n) => got[Number(n)] ?? "");
    if (r.env) return { env: fill(r.env) };
    const local = fill(r.local);
    return local?.startsWith("env/") ? null : { local };
  }
  return null;
}

export const isForgeKind = (kind: string | null | undefined) =>
  ["github", "gitlab", "bitbucket", "bitbucket_dc", "gitea", "forgejo"].includes(kind ?? "");

/** A move that is under way: poll it. */
export const moving = (m: Move | null | undefined) =>
  m?.status === "queued" || m?.status === "running";
