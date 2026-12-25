// Builds the browser files of data request forms (14 §16) into server/priv/static/dsr, which every Ket install serves
// under /p/v1/dsr/: widget.js (the script snippet), page.js (the hosted pages) and page.css (inlined by the server).
// The files are committed; `--check` and test/dsr.test.ts fail when one is stale.
import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
export const OUT = join(root, "../../server/priv/static/dsr");
// the bundler of @ket/js; this package needs none of its own
const { build } = createRequire(join(root, "../sdk-js/package.json"))("esbuild");
const LICENSE = "/*! Ket data request form, AGPL-3.0 */";

/** The files, `{name: text}`. */
export async function files() {
  const out = {};
  for (const [name, entry] of [
    ["widget.js", "src/dsr/embed.ts"],
    ["page.js", "src/dsr/page.ts"],
  ]) {
    const r = await build({
      entryPoints: [join(root, entry)],
      bundle: true,
      minify: true,
      write: false,
      format: "iife",
      target: ["es2022"],
      charset: "utf8",
      legalComments: "none",
      banner: { js: LICENSE },
    });
    out[name] = r.outputFiles[0].text;
  }
  const css = await build({
    stdin: {
      contents: `export { formCss, pageCss, widgetCss } from "./src/dsr/styles.ts"`,
      resolveDir: root,
    },
    bundle: true,
    write: false,
    format: "esm",
  });
  const m = await import(
    `data:text/javascript;base64,${Buffer.from(css.outputFiles[0].text).toString("base64")}`
  );
  const min = await build({
    stdin: { contents: m.formCss + m.pageCss, loader: "css" },
    minify: true,
    write: false,
    target: ["chrome111", "safari16.4", "firefox121"],
  });
  out["page.css"] = min.outputFiles[0].text;
  return out;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const check = process.argv.includes("--check");
  for (const [name, text] of Object.entries(await files())) {
    const file = join(OUT, name);
    if (!check) writeFileSync(file, text);
    else if (readFileSync(file, "utf8") !== text) {
      console.error(`stale ${file}; run pnpm --filter @ket/ui dsr`);
      process.exitCode = 1;
    }
  }
}
