import assert from "node:assert/strict";
import { test } from "node:test";
import type { Docker } from "../src/docker.ts";
import { checkDocker, checkImage, stepFix } from "../src/install.ts";
import type { Answers } from "../src/model.ts";
import {
  checkDisk,
  checkPorts,
  checkStorage,
  memoryWarning,
  portProblem,
  registryFix,
} from "../src/preflight.ts";
import { type AskCtx, ask } from "../src/questions.ts";
import { memTerm } from "../src/term.ts";
import { makeUi, SetupError } from "../src/tui.ts";

type Reply = { code?: number; out?: string; err?: string };
const fake =
  (handler: (args: string[]) => Reply): Docker =>
  async (args) => {
    const r = handler(args);
    return { code: r.code ?? 0, out: r.out ?? "", err: r.err ?? "" };
  };

const fails = async (p: Promise<unknown>, message: RegExp, fix: RegExp): Promise<void> => {
  await assert.rejects(p, (e: unknown) => {
    assert.ok(e instanceof SetupError);
    assert.match(e.message, message);
    assert.match(e.fix, fix);
    return true;
  });
};

const engine = (server: Record<string, unknown>, info: Record<string, unknown> = {}) =>
  fake((a) => ({
    out: JSON.stringify(
      a[0] === "version"
        ? { Client: { Version: "29" }, Server: { Version: "29", ...server } }
        : info,
    ),
  }));

test("docker: missing, stopped, Podman, Windows containers and 32-bit hosts each name the command per OS", async () => {
  const missing = fake(() => ({ code: 127 }));
  await fails(checkDocker(missing, "win32"), /not installed/, /winget install .*DockerDesktop/);
  await fails(checkDocker(missing, "darwin"), /not installed/, /brew install --cask docker/);
  await fails(checkDocker(missing, "linux"), /not installed/, /get\.docker\.com/);
  const down = fake(() => ({ code: 1, err: "Cannot connect to the Docker daemon" }));
  await fails(checkDocker(down, "linux"), /does not answer/, /sudo systemctl start docker/);
  await fails(checkDocker(down, "win32"), /does not answer/, /docker desktop start/);
  const denied = fake(() => ({ code: 1, err: "permission denied: /var/run/docker.sock" }));
  await fails(checkDocker(denied, "linux"), /./, /usermod -aG docker/);
  const podman = fake(() => ({ out: "{}", err: "Emulate Docker CLI using podman." }));
  await fails(checkDocker(podman, "linux"), /Podman/, /podman-docker/);
  await fails(checkDocker(engine({ Os: "windows" }), "win32"), /Windows containers/, /SwitchLinux/);
  await fails(checkDocker(engine({ Arch: "arm" }), "linux"), /runs on arm/, /64-bit/);
  const ok = await checkDocker(engine({ Os: "linux", Arch: "arm64" }, { MemoryLimit: false }));
  assert.equal(ok.memoryLimit, false);
});

test("no internet: a local copy of the image is used, else the fix says how to carry one over", async () => {
  const err = "dial tcp: lookup ghcr.io: no such host";
  const ui = makeUi(memTerm([]));
  const here = fake((a) => (a[0] === "manifest" ? { code: 1, err } : {}));
  assert.equal(await checkImage(here, ui, "ghcr.io/o/ket:1"), false);
  const none = fake(() => ({ code: 1, err }));
  await fails(checkImage(none, ui, "ghcr.io/o/ket:1"), /cannot read/, /docker save .*docker load/);
});

test("network and engine errors name their own fix", () => {
  const cases: [string, RegExp][] = [
    ["x509: certificate has expired or is not yet valid", /clock/],
    ["toomanyrequests: You have reached your pull rate limit", /docker login/],
    ["no matching manifest for linux/arm64/v8", /DuckDB/],
    ["proxyconnect tcp: dial tcp 10.0.0.1:3128", /HTTP_PROXY/],
  ];
  for (const [err, re] of cases) assert.match(registryFix(err, "i") ?? "", re, err);
  assert.equal(registryFix("something else", "i"), null);
  assert.match(stepFix("could not find an available, non-overlapping IPv4 address pool"), /./);
  assert.match(stepFix("all predefined address pools have been fully subnetted"), /network prune/);
  assert.match(stepFix("Pool overlaps with other one on this address space"), /subnet/);
  assert.match(stepFix("bind source path does not exist: /srv/ket"), /mkdir -p/);
});

test("disk: df in a container; an answer it cannot read is no reason to stop", async () => {
  const df = (kb: number) => fake(() => ({ out: `Filesystem\noverlay 1 1 ${kb} 1% /\n` }));
  await checkDisk(df(10 * 1024 ** 2), "i", 5, "linux");
  await fails(checkDisk(df(1024 ** 2), "i", 5, "linux"), /1\.0 GiB free/, /docker system prune/);
  await fails(checkDisk(df(1024 ** 2), "i", 5, "linux", "/srv"), /in \/srv/, /another directory/);
  await checkDisk(df(1), "i", 0, "linux");
  await checkDisk(
    fake(() => ({ code: 126, err: "no df" })),
    "i",
    5,
    "linux",
  );
});

test("ports: who holds it, what Windows reserves, rootless Docker, the same port twice", async () => {
  const busy = (err: string, ps = "") =>
    fake((a) => (a[0] === "ps" ? { out: ps } : { code: 125, err }));
  const p = { host: "", port: 80 };
  const taken = "Bind for 0.0.0.0:80 failed: port is already allocated";
  const held = await portProblem(busy(taken, "nginx\t"), "i", "ket", p, "linux");
  assert.deepEqual(held, [
    "port 80 is in use by the container nginx",
    "docker stop nginx, or choose another port",
  ]);
  assert.equal(await portProblem(busy(taken, "ket\tket"), "i", "ket", p, "linux"), null);
  assert.match((await portProblem(busy(taken), "i", "ket", p, "win32"))?.[1] ?? "", /netstat -ano/);
  const reserved = busy("forbidden by its access permissions");
  assert.match(
    (await portProblem(reserved, "i", "ket", p, "win32"))?.[1] ?? "",
    /excludedportrange/,
  );
  const rootless = busy("cannot expose privileged port 80");
  assert.match((await portProblem(rootless, "i", "ket", p, "linux"))?.[1] ?? "", /setcap/);
  const twice = [
    { host: "", port: 80, container: "ket" },
    { host: "127.0.0.1", port: 80, container: "ket" },
  ];
  await fails(
    checkPorts(
      fake(() => ({})),
      "i",
      "ket",
      twice,
      "linux",
    ),
    /asked for twice/,
    /different/,
  );
});

test("storage: a missing or used volume, a directory Ket may not write to", async () => {
  const a = (kind: "existing" | "bind", source: string) =>
    ({ name: "ket", image: "i", storage: { kind, source } }) as Answers;
  await fails(
    checkStorage(
      fake(() => ({ code: 1 })),
      a("existing", "v"),
    ),
    /does not exist/,
    /volume create v/,
  );
  const used = fake((x) => (x[0] === "ps" ? { out: "other\t\n" } : {}));
  await fails(
    checkStorage(used, a("existing", "v")),
    /in use by the running container other/,
    /docker stop other/,
  );
  const denied = fake((x) => (x[0] === "run" ? { code: 1, err: "Permission denied" } : {}));
  await fails(
    checkStorage(denied, a("bind", "/srv/ket")),
    /may not write/,
    /sudo chown -R .* \/srv\/ket/,
  );
  const gone = fake((x) =>
    x[0] === "run" ? { code: 125, err: "bind source path does not exist" } : {},
  );
  await fails(checkStorage(gone, a("bind", "/srv/ket")), /does not exist/, /mkdir -p \/srv\/ket/);
});

test("memory: a database larger than the host is a warning", () => {
  const a = { analytics: { kind: "clickhouse", managed: true, memory: "4g" } } as Answers;
  assert.match(memoryWarning(a, 2 * 1024 ** 3) ?? "", /ClickHouse \(4g\).*DuckDB/);
  assert.equal(memoryWarning(a, 8 * 1024 ** 3), null);
});

test("a busy port is asked for again with the next one as the default", async () => {
  const ui = makeUi(memTerm([]));
  const asked: string[] = [];
  const failed: string[] = [];
  const ctx: AskCtx = {
    ui: {
      ...ui,
      fail: (m) => failed.push(m),
      select: async (_m, c, def) => def ?? c[0].value,
      confirm: async (m, def) => (m.startsWith("Create the first owner") ? false : def),
      text: async (m, o) => {
        if (/port/i.test(m)) asked.push(`${m} ${o?.def}`);
        return o?.def ?? "";
      },
    },
    image: "i",
    name: "ket",
    expert: false,
    memBytes: 0,
    check: async () => null,
    mapCount: async () => null,
    portProblem: async (_h, p) => (p === 8080 || p === 9090 ? `port ${p} is in use` : null),
  };
  const a = await ask(ctx);
  assert.deepEqual([a.publicPort, a.adminPort], [8081, 9091]);
  assert.deepEqual(asked, [
    "Public port 8080",
    "Public port 8081",
    "Admin port 9090",
    "Admin port 9091",
  ]);
  assert.equal(failed.length, 2);
});
