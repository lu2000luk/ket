// dist/ as npm gets it: one bundled CommonJS file and a package.json without dependencies, the layout of
// Activepieces' own pieces, so an install downloads nothing else.
import { copyFileSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";

process.chdir(fileURLToPath(new URL("..", import.meta.url)));
rmSync("dist", { recursive: true, force: true });
mkdirSync("dist");
await build({
  entryPoints: ["src/index.ts"],
  outfile: "dist/src/index.js",
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node20",
  minify: true,
  keepNames: true,
  legalComments: "none",
});
// private keeps `npm publish` from sending the sources instead of dist/
const {
  scripts: _,
  devDependencies: __,
  private: ___,
  ...pkg
} = JSON.parse(readFileSync("package.json", "utf8"));
writeFileSync("dist/package.json", `${JSON.stringify({ ...pkg, dependencies: {} }, null, 2)}\n`);
for (const f of ["README.md", "LICENSE"]) copyFileSync(f, `dist/${f}`);
