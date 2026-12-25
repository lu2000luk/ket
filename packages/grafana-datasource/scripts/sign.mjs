#!/usr/bin/env node
// Signs dist/ privately for your own Grafana (README "Sign it for your Grafana"): writes dist/MANIFEST.txt.
//   GRAFANA_ACCESS_POLICY_TOKEN=… pnpm run sign --rootUrls https://grafana.example.com/
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const argv = process.argv.slice(2).filter((a) => a !== "--");
const fail = (message) => {
  console.error(`sign: ${message}`);
  process.exit(1);
};
if (!process.env.GRAFANA_ACCESS_POLICY_TOKEN)
  fail("set GRAFANA_ACCESS_POLICY_TOKEN to a Grafana Cloud access policy token with plugins:write");
if (!argv.some((a) => a.startsWith("--rootUrls")))
  fail(
    "pass --rootUrls with your Grafana's root_url, e.g. --rootUrls https://grafana.example.com/",
  );
if (
  !fs.readdirSync(root).includes("dist") ||
  !fs.readdirSync(`${root}/dist`).some((f) => f.startsWith("gpx_ket"))
)
  fail("build the plugin with its backend first: pnpm build:backend (signing covers every file)");

const { status } = spawnSync("npx", ["--yes", "@grafana/sign-plugin@4.0.0", ...argv], {
  cwd: root,
  stdio: "inherit",
  shell: process.platform === "win32",
});
if (status !== 0) process.exit(status ?? 1);

// the signer writes Windows separators, which Grafana reports as a modified signature
const manifest = `${root}/dist/MANIFEST.txt`;
fs.writeFileSync(manifest, fs.readFileSync(manifest, "utf8").replaceAll("\\\\", "/"));
