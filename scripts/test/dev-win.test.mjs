// `scripts/dev-win check` over a made-up PC: stub commands first on PATH, a temporary checkout with the two scripts.
// Run it in Git Bash (or any POSIX shell): node --test scripts/test/dev-win.test.mjs
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";

const scripts = join(dirname(fileURLToPath(import.meta.url)), "..");
const root = mkdtempSync(join(tmpdir(), "ket-dev-win-"));
after(() => rmSync(root, { recursive: true, force: true }));
mkdirSync(join(root, "scripts"));
for (const f of ["dev-win", "dev-win-check.sh"]) cpSync(join(scripts, f), join(root, "scripts", f));
mkdirSync(join(root, "apps/web/node_modules/vite"), { recursive: true });

let n = 0;
/** Runs the script with `stubs` ({command: shell body}) in front of PATH. */
async function devWin(stubs, env = {}, args = ["check"], base = process.env.PATH) {
  const bin = join(root, `bin${n++}`);
  mkdirSync(bin);
  const all = { uname: "echo MINGW64_NT-10.0", pnpm: ":", npm: ":", df: df(100), ...stubs };
  for (const [name, body] of Object.entries(all)) {
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(bin, name), 0o755);
  }
  // not spawnSync: the listener of a busy port lives in this process
  const child = spawn("sh", [join(root, "scripts/dev-win"), ...args], {
    env: {
      ...process.env,
      KET_DEV_WEB_PORT: String(await freePort()),
      KET_DEV_PORT: String(await freePort()),
      ...env,
      PATH: `${bin}${delimiter}${base}`,
    },
  });
  let out = "";
  child.stdout.on("data", (d) => (out += d));
  child.stderr.on("data", (d) => (out += d));
  const code = await new Promise((r) => child.on("close", r));
  return { code, out };
}

const df = (gib) =>
  `echo "Filesystem blocks used avail cap mount"; echo "C: 1 1 ${gib * 1024 ** 2} 1% /c"`;
/** A docker whose daemon runs, with nothing published but the dev databases. */
const docker = (extra = "", mem = 16 * 1024 ** 3) => `
case "$*" in
  ${extra}
  "info -f"*) echo "linux ${mem}" ;;
  *publish=15432*) echo ket-dev-postgres ;;
  *publish=18123*) echo ket-dev-clickhouse ;;
  "ps "*) ;;
  *) exit 1 ;;
esac`;

const listen = () =>
  new Promise((r) => {
    const s = net.createServer().listen(0, "127.0.0.1", () => r(s));
  });
async function freePort() {
  const s = await listen();
  const { port } = s.address();
  await new Promise((r) => s.close(r));
  return port;
}

test("a ready PC passes", async () => {
  const r = await devWin({ docker: docker() });
  assert.equal(r.code, 0, r.out);
  assert.match(r.out, /ready: just dev-win/);
  assert.doesNotMatch(r.out, /✖|⚠/);
});

test("every problem is listed at once, each with its fix", async () => {
  const s = await listen();
  const { port } = s.address();
  rmSync(join(root, "apps/web/node_modules/vite"), { recursive: true });
  const r = await devWin({ docker: docker(), df: df(1) }, { KET_DEV_WEB_PORT: String(port) });
  mkdirSync(join(root, "apps/web/node_modules/vite"));
  s.close();
  assert.equal(r.code, 1);
  assert.match(r.out, /JS packages are not installed\n {2}Fix: mise x -- pnpm i/);
  assert.match(r.out, new RegExp(`port ${port} \\(the dashboard\\) is in use by another program`));
  assert.match(r.out, new RegExp(`findstr :${port}.*KET_DEV_WEB_PORT=${port + 1} just dev-win`));
  assert.match(r.out, /1\.0 GiB free on this disk, the dev setup wants 10/);
  assert.match(r.out, /3 to fix first; nothing was started/);
});

test("Docker: stopped, Windows containers, little memory", async () => {
  const down = await devWin({ docker: 'echo "error during connect: pipe not found" >&2; exit 1' });
  assert.equal(down.code, 1);
  assert.match(down.out, /does not answer: error during connect.*\n {2}Fix: docker desktop start/);
  const windows = await devWin({ docker: 'case "$1" in info) echo "windows 17179869184" ;; esac' });
  assert.match(windows.out, /Windows containers.*\n.*-SwitchLinuxEngine/);
  const small = await devWin({ docker: docker("", 2 * 1024 ** 3) });
  assert.equal(small.code, 0, small.out);
  assert.match(small.out, /⚠ Docker has 2\.0 GiB of memory.*\.wslconfig/);
});

test("Docker not installed", { skip: existsSync("/usr/bin/docker") }, async () => {
  const path = process.env.PATH.split(delimiter).filter((d) => !/docker/i.test(d));
  if (
    spawnSync("sh", ["-c", "command -v docker"], {
      env: { ...process.env, PATH: path.join(delimiter) },
    }).status === 0
  )
    return;
  const r = await devWin({}, {}, ["check"], path.join(delimiter));
  assert.match(r.out, /docker is not installed.*\n {2}Fix: winget install/);
});

test("a port held by a container, a port that is no number, the same port twice", async () => {
  const s = await listen();
  const { port } = s.address();
  const held = await devWin(
    { docker: docker(`*publish=${port}*) echo grafana ;;`) },
    { KET_DEV_PORT: String(port) },
  );
  s.close();
  assert.match(
    held.out,
    /\(the server\) is in use by the container grafana\n {2}Fix: docker stop grafana/,
  );
  const nan = await devWin({ docker: docker() }, { KET_DEV_PORT: "abc" });
  assert.match(nan.out, /'abc' is no port number/);
  const same = await devWin(
    { docker: docker() },
    { KET_DEV_PORT: "5180", KET_DEV_WEB_PORT: "5180" },
  );
  assert.match(same.out, /want the same port 5180/);
});

test("the server of another checkout is running", async () => {
  const running = `*State.Running*) echo true ;;\n  *ket.dev-root*) echo 12345 ;;`;
  const r = await devWin({ docker: docker(running) });
  assert.equal(r.code, 1);
  assert.match(r.out, /another checkout is running\n {2}Fix: scripts\/dev-win stop/);
});

test("up starts nothing before the checks pass, and says why a step failed", async () => {
  const blocked = await devWin({ docker: docker(), df: df(1) }, {}, ["up"]);
  assert.equal(blocked.code, 1);
  assert.doesNotMatch(blocked.out, /compose/);
  // the databases cannot be pulled without a network
  const offline = await devWin(
    {
      docker: docker(
        `"compose "*) echo "dial tcp: lookup registry-1.docker.io: no such host" >&2; exit 1 ;;`,
      ),
      curl: "exit 7",
    },
    {},
    ["up"],
  );
  assert.equal(offline.code, 1);
  assert.match(
    offline.out,
    /dev databases did not start: this PC could not reach the internet\n {2}Fix: check the connection/,
  );
});
