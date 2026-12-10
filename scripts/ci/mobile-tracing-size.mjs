// Size budgets of the mobile zero-config tracing (21 §6.3, 02 §14.4), reported in CI:
// - Android: the tracing classes added to the AAR (core's tracer + the sdk module's integrations), their compressed
//   bytes in the jars (what the AAR grows by), ≤ 60 KB. Needs `./gradlew :core:jar :sdk:bundleReleaseAar` first; skipped when the outputs are missing.
// - React Native: @ket/react-native-tracing bundled and minified with esbuild, ≤ 50 KB of JS.
// - Flutter: the Dart sources of ket_tracing, ≤ 50 KB.
// - iOS: KetTracing's Swift sources are reported; the ≤ 400 KB arm64 budget needs an Xcode build (macOS).
// Usage: node scripts/ci/mobile-tracing-size.mjs
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { inflateRawSync } from "node:zlib";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "../..");
const KB = 1024;
let failed = false;

const report = (name, bytes, budget) => {
  if (bytes == null) return console.log(`skip ${name}: not built here`);
  const ok = budget == null || bytes <= budget;
  if (!ok) failed = true;
  console.log(
    `${ok ? "ok  " : "FAIL"} ${name}: ${bytes} B${budget ? `, budget ${budget} B` : ""} (21 §6.3)`,
  );
};

/** The entries of a zip (name → compressed size and the uncompressed bytes), from its central directory. */
function unzip(buf) {
  const out = new Map();
  let eocd = buf.length - 22;
  while (eocd >= 0 && buf.readUInt32LE(eocd) !== 0x06054b50) eocd--;
  let p = buf.readUInt32LE(eocd + 16);
  const n = buf.readUInt16LE(eocd + 10);
  for (let i = 0; i < n; i++) {
    const method = buf.readUInt16LE(p + 10);
    const csize = buf.readUInt32LE(p + 20);
    const nameLen = buf.readUInt16LE(p + 28);
    const extra = buf.readUInt16LE(p + 30);
    const comment = buf.readUInt16LE(p + 32);
    const local = buf.readUInt32LE(p + 42);
    const name = buf.toString("utf8", p + 46, p + 46 + nameLen);
    const data = local + 30 + buf.readUInt16LE(local + 26) + buf.readUInt16LE(local + 28);
    const raw = buf.subarray(data, data + csize);
    out.set(name, { csize, data: () => (method === 8 ? inflateRawSync(raw) : raw) });
    p += 46 + nameLen + extra + comment;
  }
  return out;
}

function android() {
  const jar = join(ROOT, "packages/sdk-kotlin/core/build/libs/core.jar");
  const aar = join(ROOT, "packages/sdk-kotlin/sdk/build/outputs/aar/sdk-release.aar");
  if (!existsSync(jar) || !existsSync(aar)) return null;
  const core = unzip(readFileSync(jar));
  const sdk = unzip(unzip(readFileSync(aar)).get("classes.jar").data());
  const sum = (m, re) => [...m].filter(([k]) => re.test(k)).reduce((s, [, f]) => s + f.csize, 0);
  return (
    sum(core, /^dev\/ket\/(KetTracing|KetSpan|SpanData|TracingKt)[^/]*\.class$/) +
    sum(
      sdk,
      /^dev\/ket\/android\/(Tracing|FrameCounter|FramesListener|FragmentLoads|KetOkHttp|KetInterceptor)[^/]*\.class$/,
    )
  );
}

function rn() {
  const PKG = join(ROOT, "packages/sdk-js");
  const esbuild = createRequire(join(PKG, "package.json"))("esbuild");
  const r = esbuild.buildSync({
    entryPoints: [join(ROOT, "packages/sdk-rn/src/index.ts")],
    bundle: true,
    minify: true,
    format: "esm",
    write: false,
    platform: "neutral",
  });
  return r.outputFiles[0].contents.length;
}

const files = (dir, ext) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        return statSync(p).isDirectory() ? files(p, ext) : p.endsWith(ext) ? [p] : [];
      })
    : [];
const bytes = (dir, ext) => files(dir, ext).reduce((s, f) => s + statSync(f).size, 0);

report("Android tracing classes (core tracer + sdk integrations)", android(), 60 * KB);
report("@ket/react-native-tracing (minified JS)", rn(), 50 * KB);
report(
  "ket_tracing (Flutter, Dart sources)",
  bytes(join(ROOT, "packages/sdk-flutter/ket_tracing/lib"), ".dart"),
  50 * KB,
);
report(
  "KetTracing (iOS, Swift sources; the 400 KB arm64 budget is measured by an Xcode build)",
  bytes(join(ROOT, "packages/sdk-swift/Sources"), ".swift"),
);
if (failed) process.exit(1);
