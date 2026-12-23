// Builds the browser files of the signing pages (22 §14) into server/priv/static/sign, served under /p/v1/sign/:
// sign.js and page.css (inlined by the server); the fonts beside them come from runtime/render/fonts/hands.py. The files
// are committed; test/sign.test.ts fails when one is stale.
import { writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
export const OUT = join(root, "../../server/priv/static/sign");
// the bundler of @ket/js; this package needs none of its own
const { build } = createRequire(join(root, "../sdk-js/package.json"))("esbuild");

/** The files, `{name: text}`. */
export async function files() {
  const js = await build({
    entryPoints: [join(root, "src/sign/page.ts")],
    bundle: true,
    minify: true,
    write: false,
    format: "iife",
    target: ["es2022"],
    charset: "utf8",
    legalComments: "none",
    banner: { js: "/*! Ket signing page, AGPL-3.0 */" },
  });
  const styles = await build({
    stdin: {
      contents: `export { formCss, pageCss } from "./src/dsr/styles.ts";export { signCss } from "./src/sign/styles.ts"`,
      resolveDir: root,
    },
    bundle: true,
    write: false,
    format: "esm",
  });
  const m = await import(
    `data:text/javascript;base64,${Buffer.from(styles.outputFiles[0].text).toString("base64")}`
  );
  const css = await build({
    stdin: { contents: m.formCss + m.pageCss + m.signCss, loader: "css" },
    minify: true,
    write: false,
    target: ["chrome111", "safari16.4", "firefox121"],
  });
  return { "sign.js": js.outputFiles[0].text, "page.css": css.outputFiles[0].text };
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  for (const [name, text] of Object.entries(await files())) writeFileSync(join(OUT, name), text);
