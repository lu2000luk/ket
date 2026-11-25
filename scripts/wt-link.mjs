#!/usr/bin/env node
// Give a git worktree the main checkout's node_modules without a second install (saves disk on agent worktrees).
// Root node_modules becomes one junction to the main checkout's; each workspace package gets a real node_modules
// whose entries are junctions to the main checkout's packages, except workspace packages (@ket/*), which point at
// this worktree's own sources so edits there are seen. .bin shims are copied; .vite caches are not shared.
// Usage (cwd inside the worktree): node <main checkout>/scripts/wt-link.mjs   link
//                            node scripts/wt-link.mjs --unlink remove the links (before a real `pnpm i`; never run
//                                                              pnpm i while linked: it would write into the main checkout)
//                            node scripts/wt-link.mjs --remove unlink, then `git worktree remove --force` this worktree
// Never `git worktree remove` or `rm -rf` a linked worktree directly: Git for Windows deletes through junctions.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

// the worktree is the one around the cwd, so the main checkout's copy works for branches that predate this script
const git = (...a) => execFileSync("git", a).toString().trim();
const here = path.resolve(git("rev-parse", "--show-toplevel"));
const main = path.resolve(git("rev-parse", "--path-format=absolute", "--git-common-dir"), "..");
if (path.relative(main, here) === "") {
  console.error("wt-link: this is the main checkout, nothing to do");
  process.exit(0);
}
const isLink = (p) => {
  try {
    return fs.lstatSync(p).isSymbolicLink();
  } catch {
    return false;
  }
};
const exists = (p) => {
  try {
    fs.lstatSync(p);
    return true;
  } catch {
    return false;
  }
};
const link = (target, at) => fs.symlinkSync(target, at, "junction");
// removes a junction/symlink itself, never what it points to
const unlinkOnly = (p) => (process.platform === "win32" ? fs.rmdirSync(p) : fs.unlinkSync(p));

const pkgDirs = [];
for (const glob of ["apps", "packages", "runtime", path.join("runtime", "spikes")]) {
  const base = path.join(main, glob);
  if (!fs.existsSync(base)) continue;
  for (const d of fs.readdirSync(base)) {
    if (fs.existsSync(path.join(base, d, "node_modules"))) pkgDirs.push(path.join(glob, d));
  }
}

// a link target inside the main checkout but outside any node_modules is a workspace package: use ours
const mapTarget = (real) => {
  const rel = path.relative(main, real);
  if (!rel.startsWith("..") && !rel.split(path.sep).includes("node_modules"))
    return path.join(here, rel);
  return real;
};

function linkEntries(fromDir, toDir) {
  fs.mkdirSync(toDir, { recursive: true });
  for (const name of fs.readdirSync(fromDir)) {
    if (name.startsWith(".vite") || name === ".cache") continue;
    const from = path.join(fromDir, name);
    const to = path.join(toDir, name);
    if (exists(to)) continue;
    if (name === ".bin") {
      fs.cpSync(from, to, { recursive: true });
    } else if (name.startsWith("@") && !isLink(from)) {
      linkEntries(from, to);
    } else {
      link(mapTarget(fs.realpathSync(from)), to);
    }
  }
}

function unlinkTree(dir) {
  if (!exists(dir)) return;
  if (isLink(dir)) return unlinkOnly(dir);
  for (const name of fs.readdirSync(dir)) {
    const p = path.join(dir, name);
    if (isLink(p)) unlinkOnly(p);
    else if (name.startsWith("@")) unlinkTree(p);
  }
  // what is left (.bin copies, caches) is local to this worktree; links are gone, so recursion cannot escape
  fs.rmSync(dir, { recursive: true, force: true });
}

if (process.argv.includes("--unlink") || process.argv.includes("--remove")) {
  unlinkTree(path.join(here, "node_modules"));
  for (const d of pkgDirs) unlinkTree(path.join(here, d, "node_modules"));
  console.log("wt-link: unlinked");
  if (process.argv.includes("--remove")) {
    process.chdir(main);
    // shortcut: Windows cannot delete a directory a shell still sits in; cd out of the worktree first if this fails
    execFileSync("git", ["worktree", "remove", "--force", here], { stdio: "inherit" });
    console.log(`wt-link: removed ${here}`);
  }
} else {
  const root = path.join(here, "node_modules");
  if (!exists(root)) link(path.join(main, "node_modules"), root);
  for (const d of pkgDirs)
    if (fs.existsSync(path.join(here, d)))
      linkEntries(path.join(main, d, "node_modules"), path.join(here, d, "node_modules"));
  console.log(`wt-link: linked node_modules from ${main}`);
}
