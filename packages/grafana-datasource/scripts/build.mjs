#!/usr/bin/env node
// Builds the plugin into dist/ (the folder Grafana loads).
//   node scripts/build.mjs             the frontend, plugin.json, README, licence and logo
//   … --backend [--targets host|all]   also the Go backend (Go from mise.toml), by default for every platform below
//   … --zip                            also ket-ket-datasource-<version>.zip, for GF_INSTALL_PLUGINS
//   … --out <dir>                      somewhere else than dist/
//   … --id <org>-ket-datasource        another plugin id: Grafana signs only ids that start with your org's slug
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { build } from "esbuild";

const TARGETS = ["linux/amd64", "linux/arm64", "darwin/amd64", "darwin/arm64", "windows/amd64"];
// Grafana hands these to plugins at run time
const PROVIDED = ["@grafana/data", "@grafana/runtime", "@grafana/ui", "react"];

const { values: args } = parseArgs({
  options: {
    backend: { type: "boolean", default: false },
    targets: { type: "string", default: "all" },
    out: { type: "string", default: "dist" },
    zip: { type: "boolean", default: false },
    id: { type: "string", default: "ket-ket-datasource" },
  },
});
const fail = (message) => {
  console.error(`build: ${message}`);
  process.exit(1);
};
if (!/^[0-9a-z]+-([0-9a-z]+-)?datasource$/.test(args.id))
  fail(`--id ${args.id} is not a data source id: use <org>-<name>-datasource in lower case`);
if (!["host", "all"].includes(args.targets)) fail("--targets is host or all");
if (args.zip && !args.backend) fail("--zip needs --backend: Grafana refuses the plugin without it");

const root = fileURLToPath(new URL("..", import.meta.url));
const at = (...p) => path.join(root, ...p);
const dist = path.resolve(root, args.out);
const { version } = JSON.parse(fs.readFileSync(at("package.json"), "utf8"));

fs.rmSync(dist, { recursive: true, force: true });
fs.mkdirSync(dist, { recursive: true });

// Grafana loads module.js as an AMD module, a format esbuild lacks: wrap its CommonJS output in define()
await build({
  entryPoints: [at("src/module.ts")],
  outfile: path.join(dist, "module.js"),
  bundle: true,
  minify: true,
  format: "cjs",
  platform: "browser",
  target: "es2022",
  jsx: "transform",
  external: PROVIDED,
  banner: {
    js: `define(${JSON.stringify(PROVIDED)},function(...deps){var names=${JSON.stringify(PROVIDED)},require=function(n){return deps[names.indexOf(n)]},module={exports:{}};`,
  },
  footer: { js: "return module.exports});" },
});

const manifest = fs
  .readFileSync(at("src/plugin.json"), "utf8")
  .replaceAll("%PLUGIN_ID%", args.id)
  .replaceAll("%VERSION%", version)
  .replaceAll("%TODAY%", new Date().toISOString().slice(0, 10));
fs.writeFileSync(path.join(dist, "plugin.json"), manifest);
fs.cpSync(at("src/img"), path.join(dist, "img"), { recursive: true });
for (const file of ["README.md", "CHANGELOG.md"]) fs.copyFileSync(at(file), path.join(dist, file));
fs.copyFileSync(at("../../LICENSE"), path.join(dist, "LICENSE"));

if (args.backend) {
  const go = (argv, env = {}) => {
    try {
      return execFileSync("go", argv, {
        cwd: root,
        env: { ...process.env, ...env },
        stdio: ["ignore", "pipe", "inherit"],
      })
        .toString()
        .trim();
    } catch (e) {
      return fail(
        e.code === "ENOENT"
          ? "go is not installed: run `mise install` in packages/grafana-datasource and start this with `mise x -- node scripts/build.mjs`"
          : `go ${argv.join(" ")} failed (see above)`,
      );
    }
  };
  const targets =
    args.targets === "all" ? TARGETS : [`${go(["env", "GOOS"])}/${go(["env", "GOARCH"])}`];
  for (const target of targets) {
    const [GOOS, GOARCH] = target.split("/");
    const out = `gpx_ket_${GOOS}_${GOARCH}${GOOS === "windows" ? ".exe" : ""}`;
    go(["build", "-trimpath", "-ldflags=-s -w", "-o", path.join(dist, out), "./pkg"], {
      CGO_ENABLED: "0",
      GOOS,
      GOARCH,
    });
    fs.chmodSync(path.join(dist, out), 0o755);
  }
}

if (args.zip) {
  // one top folder named after the plugin id, as `grafana cli` unpacks it; `zip` keeps the executable bit
  const stage = at("out");
  fs.rmSync(stage, { recursive: true, force: true });
  fs.cpSync(dist, path.join(stage, args.id), { recursive: true });
  const name = `${args.id}-${version}.zip`;
  try {
    execFileSync("zip", ["-qr", name, args.id], { cwd: stage, stdio: "inherit" });
  } catch (e) {
    fail(
      e.code === "ENOENT"
        ? "zip is not installed: install it (apt install zip), or copy the build to Grafana's plugin folder instead"
        : e.message,
    );
  }
  console.log(path.join("out", name));
}
