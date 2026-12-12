// Docs bundles (30 §14.3, switch `BUNDLES`): the tree an instance downloads with `docs.refresh`, the same files as
// the image's `priv/docs` (prose, generated references and data, the site's `llms.txt`) without `plan/` and
// `spikes/`, as `bundles/ket-docs-<x.y>.tar.gz` plus `bundles/index.json`. Only `.md`, `.txt` and `.json` files of at
// most 512 KB go in (`Ket.Docs.Bundles` refuses anything else). The tarball is deterministic: sorted entries, zero
// times and ids, so an unchanged tree keeps its sha256.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";
import { EXCLUDED } from "./tree.ts";

export const MAX_FILE = 512 * 1024;
const EXTS = [".md", ".txt", ".json"];

export interface BundleEntry {
  version: string;
  commit: string;
  built_at: string;
  sha256: string;
  bytes: number;
  files: number;
}

export interface Bundle {
  entry: BundleEntry;
  gz: Buffer;
  /** files left out for size (repo-relative to the docs folder) */
  skipped: string[];
}

/** The files of the bundle: `[path, bytes]`, sorted, `extra` (e.g. the site's `llms.txt`) replacing same-named files. */
export function bundleFiles(
  docsDir: string,
  extra: Record<string, string> = {},
): { files: [string, Buffer][]; skipped: string[] } {
  const out = new Map<string, Buffer>();
  const skipped: string[] = [];
  const walk = (dir: string, rel: string) => {
    for (const e of readdirSync(dir, { withFileTypes: true })) {
      const r = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) {
        if (!(rel === "" && EXCLUDED.includes(e.name))) walk(join(dir, e.name), r);
      } else if (e.isFile() && EXTS.some((x) => e.name.endsWith(x))) {
        if (statSync(join(dir, e.name)).size > MAX_FILE) skipped.push(r);
        else out.set(r, readFileSync(join(dir, e.name)));
      }
    }
  };
  walk(docsDir, "");
  for (const [name, text] of Object.entries(extra)) out.set(name, Buffer.from(text));
  return { files: [...out.entries()].sort(([a], [b]) => (a < b ? -1 : 1)), skipped };
}

/** A ustar archive of regular files (names over 100 bytes split into prefix and name). */
export function tar(files: [string, Buffer][]): Buffer {
  const parts: Buffer[] = [];
  for (const [name, body] of files) {
    parts.push(header(name, body.length), body, Buffer.alloc((512 - (body.length % 512)) % 512));
  }
  parts.push(Buffer.alloc(1024));
  return Buffer.concat(parts);
}

function header(path: string, size: number): Buffer {
  const h = Buffer.alloc(512);
  let name = path;
  let prefix = "";
  if (Buffer.byteLength(path) > 100) {
    const cut = path.lastIndexOf("/", 155);
    if (cut <= 0 || Buffer.byteLength(path.slice(cut + 1)) > 100)
      throw new Error(`bundle: path too long for ustar: ${path}`);
    prefix = path.slice(0, cut);
    name = path.slice(cut + 1);
  }
  h.write(name, 0, 100, "utf8");
  h.write(octal(0o644, 8), 100, "ascii");
  h.write(octal(0, 8), 108, "ascii");
  h.write(octal(0, 8), 116, "ascii");
  h.write(octal(size, 12), 124, "ascii");
  h.write(octal(0, 12), 136, "ascii");
  h.write("        ", 148, "ascii");
  h.write("0", 156, "ascii");
  h.write("ustar\u000000", 257, "ascii");
  h.write(prefix, 345, 155, "utf8");
  let sum = 0;
  for (const b of h) sum += b;
  h.write(`${sum.toString(8).padStart(6, "0")}\u0000 `, 148, "ascii");
  return h;
}

const octal = (n: number, width: number) => `${n.toString(8).padStart(width - 1, "0")}\u0000`;

/** Builds the bundle of `docsDir` for release line `version`. */
export function buildBundle(opts: {
  docsDir: string;
  version: string;
  commit: string;
  builtAt?: string;
  extra?: Record<string, string>;
}): Bundle {
  const { files, skipped } = bundleFiles(opts.docsDir, opts.extra);
  const gz = gzipSync(tar(files), { level: 9 });
  return {
    gz,
    skipped,
    entry: {
      version: opts.version,
      commit: opts.commit,
      built_at: opts.builtAt ?? new Date().toISOString(),
      sha256: createHash("sha256").update(gz).digest("hex"),
      bytes: gz.length,
      files: files.length,
    },
  };
}

/** Writes the tarball into `dir` and merges its entry into `dir/index.json` (one entry per version). */
export function writeBundle(dir: string, bundle: Bundle) {
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, `ket-docs-${bundle.entry.version}.tar.gz`), bundle.gz);
  const indexFile = join(dir, "index.json");
  let index: BundleEntry[] = [];
  if (existsSync(indexFile)) {
    try {
      const parsed = JSON.parse(readFileSync(indexFile, "utf8"));
      if (Array.isArray(parsed)) index = parsed;
    } catch {
      index = [];
    }
  }
  index = [...index.filter((e) => e.version !== bundle.entry.version), bundle.entry].sort((a, b) =>
    a.version < b.version ? 1 : -1,
  );
  writeFileSync(indexFile, `${JSON.stringify(index, null, 2)}\n`);
}

/** The release line `x.y` the bundle belongs to: `DOCS_BUNDLE_VERSION`, else the server's `mix.exs` version. */
export function bundleVersion(repoRoot: string, env: Record<string, string | undefined>): string {
  const set = env.DOCS_BUNDLE_VERSION?.trim();
  if (set) return set;
  const mix = readFileSync(join(repoRoot, "server", "mix.exs"), "utf8");
  const m = /version:\s*"(\d+)\.(\d+)\./.exec(mix);
  if (!m) throw new Error("bundle: no version in server/mix.exs (set DOCS_BUNDLE_VERSION)");
  return `${m[1]}.${m[2]}`;
}
