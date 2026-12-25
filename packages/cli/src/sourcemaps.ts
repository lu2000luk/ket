// `ket sourcemaps inject|upload` and `ket debug-files upload` (06 §2.5.4): debug ids into built JS and maps, artifact
// bundles (a zip with manifest.json) and native / ProGuard debug files, uploaded through Ops artifacts.create_upload
// → PUT → artifacts.finalize.
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, posix, relative, sep } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { crc32, deflateRawSync } from "node:zlib";
import type { Api } from "./api.ts";
import { CliError } from "./errors.ts";

type Obj = Record<string, unknown>;

const JS = /\.(m|c)?js$/;
const DEBUG_ID = /^\s*\/\/# debugId=([0-9a-fA-F-]{36})\s*$/m;
const MAP_URL = /^\s*\/\/# sourceMappingURL=(\S+)\s*$/m;

/** Every file under `dir`, as paths relative to it with `/` separators. */
export function walk(dir: string): string[] {
  const out: string[] = [];
  const go = (d: string) => {
    for (const e of readdirSync(d, { withFileTypes: true })) {
      if (e.name === "node_modules" || e.name.startsWith(".")) continue;
      const p = join(d, e.name);
      if (e.isDirectory()) go(p);
      else if (e.isFile()) out.push(relative(dir, p).split(sep).join("/"));
    }
  };
  go(dir);
  return out.sort();
}

/** A debug id from content: a UUID (v4 layout) of the SHA-256, so re-running inject is stable. */
export function debugIdOf(content: string | Buffer): string {
  const h = createHash("sha256").update(content).digest();
  h[6] = (h[6] & 0x0f) | 0x40;
  h[8] = (h[8] & 0x3f) | 0x80;
  const x = h.subarray(0, 16).toString("hex");
  return `${x.slice(0, 8)}-${x.slice(8, 12)}-${x.slice(12, 16)}-${x.slice(16, 20)}-${x.slice(20)}`;
}

/** The source map of a JS file: its `sourceMappingURL` (a relative file) if present, else `<file>.map`. */
function mapOf(file: string, js: string, files: Set<string>): string | undefined {
  const ref = MAP_URL.exec(js)?.[1];
  if (ref && !ref.startsWith("data:") && !/^[a-z]+:\/\//i.test(ref)) {
    const p = posix.normalize(posix.join(posix.dirname(file), ref));
    if (files.has(p)) return p;
  }
  return files.has(`${file}.map`) ? `${file}.map` : undefined;
}

export interface Pair {
  js: string;
  map: string;
  debugId?: string;
}

/** The JS files of `dir` with a source map, and their debug id if injected. */
export function pairs(dir: string): Pair[] {
  const files = walk(dir);
  const set = new Set(files);
  const out: Pair[] = [];
  for (const f of files.filter((f) => JS.test(f))) {
    const js = readFileSync(join(dir, f), "utf8");
    const map = mapOf(f, js, set);
    if (map) out.push({ js: f, map, debugId: DEBUG_ID.exec(js)?.[1]?.toLowerCase() });
  }
  return out;
}

/**
 * Writes `//# debugId=<id>` into each JS file with a source map and `"debugId"` into the map (the convention Sentry
 * SDKs read at runtime). Files that already carry one keep it. Returns the pairs with their ids.
 */
export function inject(dir: string): Pair[] {
  return pairs(dir).map((p) => {
    const jsPath = join(dir, p.js);
    const mapPath = join(dir, p.map);
    const js = readFileSync(jsPath, "utf8");
    const id = p.debugId ?? debugIdOf(js);
    if (!p.debugId) writeFileSync(jsPath, `${js.replace(/\s*$/, "")}\n//# debugId=${id}\n`);
    const map = JSON.parse(readFileSync(mapPath, "utf8")) as Obj;
    if (map.debugId !== id) {
      map.debugId = id;
      writeFileSync(mapPath, JSON.stringify(map));
    }
    return { ...p, debugId: id };
  });
}

/** The artifact bundle manifest (06 §2.5.4): each file's type, URL (`<prefix><path>`) and debug id. */
export function manifest(ps: Pair[], urlPrefix: string, release?: string, dist?: string): Obj {
  const prefix = urlPrefix.endsWith("/") ? urlPrefix : `${urlPrefix}/`;
  const files: Obj = {};
  for (const p of ps) {
    const headers: Obj = { sourcemap: posix.relative(posix.dirname(p.js), p.map) };
    if (p.debugId) headers["debug-id"] = p.debugId;
    files[p.js] = { type: "minified_source", url: prefix + p.js, headers };
    files[p.map] = {
      type: "source_map",
      url: prefix + p.map,
      ...(p.debugId ? { headers: { "debug-id": p.debugId } } : {}),
    };
  }
  return { files, ...(release ? { release } : {}), ...(dist ? { dist } : {}) };
}

/** A zip archive (deflate) of `entries`; plain PKZIP, read by Erlang's `:zip`. */
export function zip(entries: { name: string; data: Buffer }[]): Buffer {
  const locals: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  for (const e of entries) {
    const name = Buffer.from(e.name, "utf8");
    const packed = deflateRawSync(e.data);
    const crc = crc32(e.data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6); // UTF-8 names
    local.writeUInt16LE(8, 8); // deflate
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(packed.length, 18);
    local.writeUInt32LE(e.data.length, 22);
    local.writeUInt16LE(name.length, 26);
    locals.push(local, name, packed);
    const c = Buffer.alloc(46);
    c.writeUInt32LE(0x02014b50, 0);
    c.writeUInt16LE(20, 4);
    c.writeUInt16LE(20, 6);
    c.writeUInt16LE(0x0800, 8);
    c.writeUInt16LE(8, 10);
    c.writeUInt32LE(crc, 16);
    c.writeUInt32LE(packed.length, 20);
    c.writeUInt32LE(e.data.length, 24);
    c.writeUInt16LE(name.length, 28);
    c.writeUInt32LE(offset, 42);
    central.push(c, name);
    offset += local.length + name.length + packed.length;
  }
  const cd = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, cd, end]);
}

/** The artifact bundle of `dir`: every JS file with a map, the maps, and manifest.json. */
export function bundle(dir: string, urlPrefix: string, release?: string, dist?: string): Buffer {
  const ps = pairs(dir);
  if (!ps.length)
    throw new CliError(
      `no JS files with source maps under ${dir}`,
      "build with source maps on (build.sourcemap in Vite, devtool in webpack) and pass the output folder",
    );
  const entries = [
    {
      name: "manifest.json",
      data: Buffer.from(JSON.stringify(manifest(ps, urlPrefix, release, dist))),
    },
  ];
  for (const p of ps)
    entries.push(
      { name: p.js, data: readFileSync(join(dir, p.js)) },
      { name: p.map, data: readFileSync(join(dir, p.map)) },
    );
  return zip(entries);
}

/** The upload type of a debug file, from its first bytes or name (`--type` overrides). */
export function debugFileType(path: string): string {
  const b = readFileSync(path).subarray(0, 8);
  const magic = b.readUInt32BE(0);
  if (magic === 0x7f454c46) return "elf";
  if ([0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe, 0xcafebabe].includes(magic)) return "macho";
  if (b[0] === 0x4d && b[1] === 0x5a) return "pe";
  if (b.toString("latin1").startsWith("Microsoft C/C++")) return "pdb";
  if (magic === 0x0061736d) return "wasm";
  const head = readFileSync(path, "utf8").slice(0, 4096);
  if (head.startsWith("MODULE ")) return "breakpad";
  if (/ -> [\w$.]+:\s*$/m.test(head)) return "proguard";
  throw new CliError(
    `cannot tell the type of ${path}`,
    "pass --type: elf, macho, pe, pdb, wasm, breakpad or proguard",
  );
}

interface Upload {
  id: string;
  status: string;
  error?: string | null;
  artifact_count: number;
}

/** create_upload → PUT → finalize, then poll until processed, `wait` seconds at most (0: do not wait). */
export async function uploadArtifact(
  c: Api,
  f: typeof fetch,
  input: Obj,
  data: Buffer,
  wait: number,
  log: (s: string) => void,
): Promise<Upload> {
  const r = await c.call<{ upload: Upload; upload_url: string }>("artifacts.create_upload", {
    ...input,
    size_bytes: data.length,
  });
  const put = await f(r.upload_url, {
    method: "PUT",
    headers: { "content-type": "application/octet-stream" },
    body: new Uint8Array(data),
  });
  if (!put.ok)
    throw new CliError(
      `upload failed: ${put.status} ${(await put.text()).slice(0, 200)}`,
      put.status === 413
        ? "raise the body limit of the proxy in front of Ket (docs/hosting/reverse-proxy.md)"
        : "run it again; when it repeats, check the free disk space of the server",
    );
  let u = await c.call<Upload>("artifacts.finalize", {
    project_id: input.project_id,
    upload_id: r.upload.id,
  });
  log(`uploaded ${r.upload.id} (${data.length} bytes), ${u.status}\n`);
  const stop = Date.now() + wait * 1000;
  while (wait && (u.status === "queued" || u.status === "processing") && Date.now() < stop) {
    await sleep(1_000);
    u = await c.call<Upload>("artifacts.get_upload", {
      project_id: input.project_id,
      upload_id: r.upload.id,
    });
  }
  if (u.status === "failed")
    throw new CliError(
      `processing failed: ${u.error ?? "unknown error"}`,
      "check that the files belong to this build and --type fits, then upload again",
    );
  if (wait && u.status !== "done")
    throw new CliError(
      `processing did not finish in ${wait} s: ${u.status}`,
      "it goes on without the CLI: Crashes > Debug artifacts shows when it is done; --wait-timeout waits longer",
    );
  if (wait) log(`${u.status}: ${u.artifact_count} artifact(s)\n`);
  return u;
}
