// n8n's own check for verified nodes, on what `npm publish` would send (run `npm run build` first).
import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

process.chdir(fileURLToPath(new URL("..", import.meta.url)));
const dir = mkdtempSync(join(tmpdir(), "ket-n8n-"));
const windows = process.platform === "win32"; // npm is a .cmd there
try {
  const out = execFileSync(
    "npm",
    ["pack", "--json", "--ignore-scripts", "--pack-destination", dir],
    {
      encoding: "utf8",
      shell: windows,
    },
  );
  const [{ filename, files }] = JSON.parse(out);
  execFileSync("tar", ["-xzf", filename], { cwd: dir });
  console.log(files.map((f) => f.path).join("\n"));
  const cli = "node_modules/@n8n/scan-community-package/dist/cli.js";
  const { status } = spawnSync(process.execPath, [cli, join(dir, "package")], { stdio: "inherit" });
  process.exitCode = status ?? 1;
} finally {
  rmSync(dir, { recursive: true, force: true });
}
