// Builds the UI Kit vendor directory (docs/plan/19 §5) after `npm ci --ignore-scripts` of package.json in it:
// ket-esm/<n>.js, one ESM entry per runtime specifier with explicit named exports (so the CommonJS React packages
// link like ESM in the shared runtime chunks, 19 §7.4), and lock.json with the versions, licences, entries and
// every file's sha256, which Ket.UiKit.Vendor checks before compiling. Run from the vendor directory: node build.mjs
import { createHash } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join, relative, sep } from "node:path";

const dir = process.cwd();
const require = createRequire(join(dir, "package.json"));
const runtime = [
  "preact",
  "preact/hooks",
  "preact/compat",
  "preact/jsx-runtime",
  "react",
  "react-dom",
  "react-dom/client",
  "react/jsx-runtime",
  "motion",
  "motion/mini",
  "motion/react",
];
const ident = /^[A-Za-z_$][\w$]*$/;

const entries = {};
mkdirSync(join(dir, "ket-esm"), { recursive: true });
for (const [i, spec] of runtime.entries()) {
  const ns = await import(spec);
  let cjs = [];
  try {
    cjs = Object.keys(require(spec));
  } catch {
    // ESM only
  }
  const names = [...new Set([...Object.keys(ns), ...cjs])]
    .filter((n) => n !== "default" && ident.test(n))
    .sort();
  const hasDefault = "default" in ns;
  const file = `ket-esm/e${i}.js`;
  writeFileSync(
    join(dir, file),
    `export { ${names.join(", ")} } from ${JSON.stringify(spec)};\n` +
      (hasDefault ? `export { default } from ${JSON.stringify(spec)};\n` : ""),
  );
  entries[spec] = { file, default: hasDefault };
}

const deps = JSON.parse(readFileSync(join(dir, "package.json"), "utf8")).dependencies;
const packages = {};
for (const name of Object.keys(deps).sort()) {
  const p = JSON.parse(readFileSync(join(dir, "node_modules", name, "package.json"), "utf8"));
  packages[name] = {
    version: p.version,
    license: typeof p.license === "string" ? p.license : null,
  };
}

const files = {};
const walk = (d) => {
  for (const name of readdirSync(d).sort()) {
    const full = join(d, name);
    const st = statSync(full);
    if (st.isDirectory()) walk(full);
    else if (st.isFile()) {
      const rel = relative(dir, full).split(sep).join("/");
      if (rel !== "lock.json")
        files[rel] = createHash("sha256").update(readFileSync(full)).digest("hex");
    }
  }
};
walk(dir);

writeFileSync(
  join(dir, "lock.json"),
  JSON.stringify({ version: 1, packages, entries, files }, null, 1) + "\n",
);
console.log(
  `ui-vendor: ${Object.keys(packages).length} packages, ${Object.keys(files).length} files`,
);
