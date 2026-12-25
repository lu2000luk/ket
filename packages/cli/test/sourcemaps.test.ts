// ket sourcemaps inject/upload and debug-files upload (06 §2.5.4) against the fake server; the fixtures are the
// symbolizer's (native/symbolizer/tests/fixtures).
import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { inflateRawSync } from "node:zlib";
import { main } from "../src/cli.ts";
import { CliError } from "../src/errors.ts";
import { debugFileType, debugIdOf, inject, manifest, pairs, zip } from "../src/sourcemaps.ts";
import { fakeKet } from "./fake-server.ts";

const fixtures = join(import.meta.dirname, "../../../native/symbolizer/tests/fixtures");
const tmp = mkdtempSync(join(tmpdir(), "ket-sm-"));
process.env.XDG_CONFIG_HOME = join(tmp, "config");
after(() => rmSync(tmp, { recursive: true, force: true }));

function dist(name: string) {
  const d = join(tmp, name, "dist", "assets");
  mkdirSync(d, { recursive: true });
  copyFileSync(join(fixtures, "coupon.min.js"), join(d, "coupon.min.js"));
  copyFileSync(join(fixtures, "coupon.min.js.map"), join(d, "coupon.min.js.map"));
  writeFileSync(join(d, "plain.js"), "console.log(1)\n");
  return join(tmp, name, "dist");
}

// the entries of a zip built by zip(): name → inflated bytes, read from the local headers
function unzip(buf: Buffer): Record<string, Buffer> {
  const out: Record<string, Buffer> = {};
  let i = 0;
  while (buf.readUInt32LE(i) === 0x04034b50) {
    const size = buf.readUInt32LE(i + 18);
    const n = buf.readUInt16LE(i + 26);
    const name = buf.subarray(i + 30, i + 30 + n).toString();
    out[name] = inflateRawSync(buf.subarray(i + 30 + n, i + 30 + n + size));
    i += 30 + n + size;
  }
  return out;
}

test("inject writes a stable debug id into the JS file and its map, once", () => {
  const d = dist("inject");
  const [p] = inject(d);
  assert.equal(p.js, "assets/coupon.min.js");
  assert.equal(p.map, "assets/coupon.min.js.map");
  const js = readFileSync(join(d, p.js), "utf8");
  assert.match(js, new RegExp(`//# debugId=${p.debugId}\\n$`));
  assert.equal(JSON.parse(readFileSync(join(d, p.map), "utf8")).debugId, p.debugId);
  assert.equal(p.debugId, debugIdOf(readFileSync(join(fixtures, "coupon.min.js"), "utf8")));
  // a second run keeps it
  assert.deepEqual(inject(d), [p]);
  assert.equal(readFileSync(join(d, p.js), "utf8"), js);
});

test("manifest and zip: the bundle the server reads", () => {
  const d = dist("bundle");
  const ps = pairs(d);
  const m = manifest(ps, "~/static", "web@1", "a1") as {
    files: Record<string, { type: string; url: string; headers?: Record<string, string> }>;
    release: string;
  };
  assert.equal(m.release, "web@1");
  assert.deepEqual(m.files["assets/coupon.min.js"], {
    type: "minified_source",
    url: "~/static/assets/coupon.min.js",
    headers: { sourcemap: "coupon.min.js.map" },
  });
  assert.equal(m.files["assets/coupon.min.js.map"].type, "source_map");
  const z = unzip(zip([{ name: "a/b.txt", data: Buffer.from("hello hello hello") }]));
  assert.equal(z["a/b.txt"].toString(), "hello hello hello");
});

test("debug file types from their bytes", () => {
  assert.equal(debugFileType(join(fixtures, "crash.elf")), "elf");
  assert.equal(debugFileType(join(fixtures, "crash.dsym")), "macho");
  assert.equal(debugFileType(join(fixtures, "crash.sym")), "breakpad");
  assert.equal(debugFileType(join(fixtures, "mapping.txt")), "proguard");
  assert.throws(
    () => debugFileType(join(fixtures, "coupon.min.js")),
    (e) => {
      return e instanceof CliError && /--type/.test(e.fix);
    },
  );
});

test("sourcemaps upload: create_upload, PUT, finalize, wait", async () => {
  let polls = 0;
  const srv = await fakeKet({
    "POST /api/v1/projects/:project_id/artifacts/uploads": (r) => ({
      body: {
        upload: { id: "aup_1", status: "pending", artifact_count: 0, max_bytes: r.body.size_bytes },
        upload_url: `${srv.url}/api/v1/uploads/tok`,
        upload_method: "PUT",
      },
    }),
    "PUT /api/v1/uploads/tok": () => ({ body: { size_bytes: 1 } }),
    "POST /api/v1/projects/:project_id/artifacts/uploads/:upload_id/finalize": () => ({
      body: { id: "aup_1", status: "queued", artifact_count: 0 },
    }),
    "GET /api/v1/projects/:project_id/artifacts/uploads/:upload_id": () => ({
      body: { id: "aup_1", status: ++polls > 1 ? "done" : "processing", artifact_count: 1 },
    }),
  });
  try {
    const dir = join(tmp, "up");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "ket.config.json"), JSON.stringify({ url: srv.url, project: "prj_1" }));
    copyFileSync(join(fixtures, "coupon.min.js"), join(dir, "coupon.min.js"));
    copyFileSync(join(fixtures, "coupon.min.js.map"), join(dir, "coupon.min.js.map"));
    process.env.KET_TOKEN = "ket_sat_test";
    let out = "";
    let err = "";
    const io = { out: (s: string) => (out += s), err: (s: string) => (err += s), cwd: dir };
    const code = await main(
      ["sourcemaps", "upload", ".", "--release", "web@1", "--inject", "--wait"],
      io,
    );
    assert.equal(code, 0, err);
    assert.match(out, /done: 1 artifact/);
    const create = srv.reqs.find((r) => r.path.endsWith("/artifacts/uploads"));
    assert.deepEqual(
      { type: create?.body.type, release: create?.body.release },
      { type: "bundle", release: "web@1" },
    );
    const put = srv.reqs.find((r) => r.method === "PUT");
    assert.equal(Number(put?.headers["content-length"]), create?.body.size_bytes);
    assert.equal(polls, 2);

    out = "";
    const d = await main(["debug-files", "upload", join(fixtures, "mapping.txt")], io);
    assert.equal(d, 0, err);
    assert.equal(
      srv.reqs.filter((r) => r.path.endsWith("/artifacts/uploads")).at(-1)?.body.type,
      "proguard",
    );
  } finally {
    delete process.env.KET_TOKEN;
    await srv.close();
  }
});
