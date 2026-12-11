// Build step 1 (30 §5.1, §11.1) against git: lists release branches and tags with `git for-each-ref`, keeps the
// `DOCS_VERSIONS` set, and extracts a version that is not the checkout with `git archive`. A shallow clone or a tree
// without git builds the checkout only. Also the last-updated dates (one `git log` per version) and the Op modules
// for edit links. Build-time only (scripts/data.mjs, tests); never imported by the app.
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { join, relative } from "node:path";
import { opModules, parseLog } from "./source.ts";
import { type Line, manifest, releaseLines, selectLines, type Version } from "./versions.ts";

type Env = Record<string, string | undefined>;

// what an archived version needs: the docs, the reference sources and the Op modules (edit links)
const ARCHIVE = [
  "docs",
  "server/priv/openapi/ket.json",
  "packages/script-types/hooks.json",
  "server/lib/ket/ops",
];

function git(repo: string, args: string[]): string {
  return execFileSync("git", ["-C", repo, ...args], {
    encoding: "utf8",
    maxBuffer: 1 << 30,
    stdio: ["ignore", "pipe", "ignore"],
  });
}

function tryGit(repo: string, args: string[]): string | null {
  try {
    return git(repo, args).trim();
  } catch {
    return null;
  }
}

/** The manifest (30 §11.1) for `repo`, and why it is the checkout only when it is. */
export function resolveVersions(
  repo: string,
  env: Env = process.env,
): { versions: Version[]; note: string | null } {
  const head = tryGit(repo, ["rev-parse", "HEAD"]);
  const label = env.DOCS_VERSION ?? "";
  const only = (note: string) => ({
    versions: manifest({ lines: [], next: null, head, label }),
    note,
  });
  if (!head) return only("no git: checkout only");
  if (tryGit(repo, ["rev-parse", "--is-shallow-repository"]) === "true")
    return only("shallow clone: checkout only");
  const peeled = (f: string) => `%(if)%(*${f})%(then)%(*${f})%(else)%(${f})%(end)`;
  const out = git(repo, [
    "for-each-ref",
    `--format=%(refname)%09${peeled("objectname")}%09${peeled("committerdate:iso-strict")}`,
    "refs/heads/release",
    "refs/remotes",
    "refs/tags",
  ]);
  const refs = out
    .split("\n")
    .filter(Boolean)
    .map((l) => {
      const [refname, commit, date] = l.split("\t");
      return { refname, commit, date };
    });
  const picked = selectLines(releaseLines(refs), env.DOCS_VERSIONS);
  if (picked.missing.length)
    console.warn(`docs versions: no release line ${picked.missing.join(", ")}`);
  if (picked.checkout) return only("DOCS_VERSIONS=checkout");
  let next: Line | null = null;
  if (picked.next) {
    const ref = env.DOCS_NEXT_REF || "master";
    const commit = tryGit(repo, ["rev-parse", "--verify", `${ref}^{commit}`]) ?? head;
    next = {
      version: "next",
      ref,
      commit,
      date: tryGit(repo, ["show", "-s", "--format=%cI", commit]) ?? "",
    };
  }
  return { versions: manifest({ lines: picked.lines, next, head, label }), note: null };
}

/** The files of `commit` (repo paths). */
export const treeFiles = (repo: string, commit: string) =>
  new Set(git(repo, ["ls-tree", "-r", "--name-only", commit]).split("\n").filter(Boolean));

/** Extracts the sources a docs build reads from `commit` into `dest` (replaced). */
export function extract(
  repo: string,
  commit: string,
  dest: string,
  files = treeFiles(repo, commit),
) {
  rmSync(dest, { recursive: true, force: true });
  mkdirSync(dest, { recursive: true });
  const all = [...files];
  const paths = ARCHIVE.filter((p) => files.has(p) || all.some((f) => f.startsWith(`${p}/`)));
  if (!paths.length) return;
  const tar = execFileSync("git", ["-C", repo, "archive", "--format=tar", commit, "--", ...paths], {
    maxBuffer: 1 << 30,
    stdio: ["ignore", "pipe", "ignore"],
  });
  // relative cwd and stdin only: GNU tar on Windows reads `C:` in a path argument as a remote host
  execFileSync("tar", ["-xf", "-"], {
    cwd: dest,
    input: tar,
    stdio: ["pipe", "ignore", "inherit"],
  });
}

/** repo path → date of the newest commit touching it, for `docs/` at `commit` (null when shallow or no git). */
export function lastUpdated(repo: string, commit: string): Map<string, string> | null {
  if (!commit || tryGit(repo, ["rev-parse", "--is-shallow-repository"]) !== "false") return null;
  const out = tryGit(repo, [
    "log",
    "--format=%x00%cI",
    "--name-only",
    "--no-renames",
    commit,
    "--",
    "docs",
  ]);
  return out === null ? null : parseLog(out);
}

/** Op name → module file from the Op modules under `root/server/lib/ket/ops`. */
export function readOpModules(root: string): Map<string, string> {
  const dir = join(root, "server/lib/ket/ops");
  if (!existsSync(dir)) return new Map();
  const files: [string, string][] = [];
  const walk = (d: string) => {
    for (const e of readdirSync(d, { withFileTypes: true }))
      if (e.isDirectory()) walk(join(d, e.name));
      else if (e.name.endsWith(".ex"))
        files.push([
          relative(root, join(d, e.name)).replaceAll("\\", "/"),
          readFileSync(join(d, e.name), "utf8"),
        ]);
  };
  walk(dir);
  return opModules(files);
}
