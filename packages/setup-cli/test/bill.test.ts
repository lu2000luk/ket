import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { FEATURES } from "../../../apps/docs/app/features.ts";
import { renderData, renderDoc } from "../scripts/gen-bill-doc.ts";
import { fromBill, setBillTag, toBill } from "../src/bill.ts";
import { BILL_KEYS, BILL_TABLES, billKey } from "../src/bill-keys.ts";
import { run } from "../src/cli.ts";
import type { Docker, RunOpts } from "../src/docker.ts";
import { type FileIo, offerBill } from "../src/install.ts";
import { compareTags, diff, reconcileSteps, type State } from "../src/manage.ts";
import { planInstall } from "../src/plan.ts";
import { memTerm, type Term } from "../src/term.ts";
import { parseToml } from "../src/toml.ts";
import { makeUi, SetupError } from "../src/tui.ts";

const here = dirname(fileURLToPath(import.meta.url));
const FIXTURE = readFileSync(join(here, "fixtures/bill.toml"), "utf8");

test("toml: the subset parses; everything else fails with line and column", () => {
  const t = parseToml(
    [
      "# c",
      'a = "x\\"y\\u0041" # trailing',
      "b = 1_000",
      "c = false",
      "d = ['p', \"q\"]",
      "[t]",
      "e = { secret = \"S\", source = 'generated' }",
      '"quoted key" = -3',
    ].join("\n"),
  );
  assert.deepEqual(t, {
    a: 'x"yA',
    b: 1000,
    c: false,
    d: ["p", "q"],
    t: { e: { secret: "S", source: "generated" }, "quoted key": -3 },
  });
  const bad: [string, RegExp][] = [
    ['a = "open', /line 1, column \d+: unterminated string/],
    ["a = 1.5", /line 1, column 5: expected a string/],
    ["a.b = 1", /dotted keys/],
    ["a = 1\na = 2", /line 2, column \d+: duplicate key a/],
    ["[t]\n[t]", /line 2.*defined twice/],
    ["[[t]]", /arrays of tables/],
    ["a = 1 2", /line 1, column 7: unexpected/],
    ["a = { b = { c = 1 } }", /nested inline tables/],
    ["a = [1]", /arrays hold strings only/],
  ];
  for (const [src, re] of bad) assert.throws(() => parseToml(src), re, src);
});

test("bill keys: every key has a text, tables are known, defaults apply, the docs are current", () => {
  const tables = new Set(BILL_TABLES.map((t) => t.table));
  for (const k of BILL_KEYS) {
    assert.ok(tables.has(k.table), `${k.table}.${k.key}`);
    assert.ok(k.text.length > 3, `${k.table}.${k.key} has no text`);
  }
  assert.throws(() => billKey("ket", "nope"), /not in BILL_KEYS/);
  // a minimal bill gets the table's defaults
  const a = fromBill(
    'schema = 1\nname = "k"\n[image]\nrepo = "r"\ntag = "t"\n[ket]\nsecret_key_base = { secret = "KET_SECRET_KEY_BASE" }\nencryption_keys = { secret = "KET_ENCRYPTION_KEYS" }\n[analytics]\nkind = "duckdb"\n',
  );
  assert.equal(a.publicPort, billKey("ket", "public_port").default);
  assert.equal(a.adminBind, billKey("ket", "admin_bind").default);
  assert.equal(a.storage.kind, "volume");
  assert.equal(a.appDb.kind, "sqlite");
  const root = join(here, "../../..");
  assert.equal(
    readFileSync(join(root, "docs/reference/bill-toml.md"), "utf8"),
    renderDoc(readFileSync(join(root, "docs/reference/bill-toml.md"), "utf8")),
    "bill-toml.md is stale: pnpm --filter @ket/setup-cli docs:gen",
  );
  assert.equal(readFileSync(join(root, "docs/reference/data/bill.json"), "utf8"), renderData());
});

test("bill: the fixture parses; edits are validated with the table and key", () => {
  const a = fromBill(FIXTURE);
  assert.equal(a.image, "ghcr.io/lu2000luk/ket:0.1.0");
  assert.equal(a.analytics.kind, "clickhouse");
  assert.equal(a.env.KET_LOG_LEVEL, "debug");
  assert.deepEqual(Object.keys(a.secrets).sort(), [
    "KET_CH_PASSWORD",
    "KET_ENCRYPTION_KEYS",
    "KET_SECRET_KEY_BASE",
  ]);
  const broken: [string, string, RegExp][] = [
    ["public_port = 8080", "public_port = 99999", /\[ket\] public_port: a port/],
    ['container = "ket"', 'container = "other"', /\[ket\] container: must be ket/],
    ['memory = "4g"', 'memory = "lots"', /\[analytics\] memory/],
    ["schema = 1", "schema = 2", /schema must be 1/],
    ['kind = "sqlite"', 'kind = "mysql"', /\[app_db\] kind: one of/],
    ['KET_LOG_LEVEL = "debug"', 'log_level = "debug"', /not a KET_\* name/],
    ['memory = "4g"', 'memory = "4g"\nmemroy = "8g"', /\[analytics\] memroy: unknown key/],
    ['tag = "0.1.0"', "tag = 0.1.0", /line \d+, column \d+/],
    [
      '"KET_ENCRYPTION_KEYS", source = "generated"',
      '"KET_ENCRYPTION_KEYS", source = "invented"',
      /source: generated or pasted/,
    ],
  ];
  for (const [from, to, re] of broken) {
    assert.ok(FIXTURE.includes(from), from);
    assert.throws(
      () => fromBill(FIXTURE.replace(from, to)),
      (e: unknown) => e instanceof SetupError && e.exit === 2 && re.test(e.message),
      to,
    );
  }
  assert.match(setBillTag(FIXTURE, "1.2.0"), /^tag = "1\.2\.0"$/m);
  assert.equal(fromBill(setBillTag(FIXTURE, "1.2.0")).image, "ghcr.io/lu2000luk/ket:1.2.0");
});

interface World {
  containers: Map<string, { spec: string; image: string; install: string }>;
  networks: Map<string, string>;
  volumes: Map<string, string>;
  files: Set<string>;
  schema: string;
  /** Containers `docker ps` shows as exited. */
  stopped: Set<string>;
  /** `ls -A` of an existing volume or bind path mounted at /v. */
  data: string;
  /** A container whose `docker run -d` fails. */
  failRun?: string;
  /** The first docker call this matches fails (a run cut off in the middle). */
  failOn?: (args: string[]) => boolean;
  /** A container that keeps exiting (a run cut off while it starts). */
  crash?: string;
  /** The bill kept in the secrets volume. */
  bill: string;
  /** Host ports in use: port → container holding it ("" = another program). */
  busy: Map<number, string>;
  /** Free KiB `df` reports. */
  freeKb: number;
  /** `docker info`. */
  info: Record<string, unknown>;
}

const world = (): World => ({
  containers: new Map(),
  networks: new Map(),
  volumes: new Map(),
  files: new Set(),
  schema: "✔ app DB: up to date\n✔ analytics: up to date",
  stopped: new Set(),
  data: "",
  bill: "",
  busy: new Map(),
  freeKb: 100 * 1024 ** 2,
  info: {},
});

/** A docker CLI over an in-memory world: just enough of every command ket-setup runs. */
function fakeWorld(w: World) {
  const calls: { args: string[]; opts?: RunOpts }[] = [];
  const labelOf = (args: string[], key: string) =>
    (args.find((x) => x.startsWith(`${key}=`)) ?? "").slice(key.length + 1);
  const docker: Docker = async (args, opts) => {
    calls.push({ args, opts });
    const ok = (out = "") => ({ code: 0, out, err: "" });
    if (w.failOn?.(args)) return { code: 1, out: "", err: "Cannot connect to the Docker daemon" };
    const no = { code: 1, out: "", err: "No such object" };
    const [a0, a1] = args;
    const filter = labelOf(args, "label=io.ket.install");
    const last = args[args.length - 1];
    if (a0 === "version")
      return ok(JSON.stringify({ Client: { Version: "29.0" }, Server: { Version: "29.0" } }));
    if (a0 === "info") return ok(JSON.stringify(w.info));
    if (a0 === "manifest" || a0 === "pull" || a0 === "exec") return ok("{}");
    if (a0 === "ps" && args.some((x) => x.startsWith("publish="))) {
      const by = w.busy.get(Number(labelOf(args, "publish"))) ?? "";
      return ok(by === "" ? "" : `${by}\t${w.containers.get(by)?.install ?? ""}`);
    }
    if (a0 === "ps" && args.some((x) => x.startsWith("volume="))) return ok("");
    if (a0 === "ps") {
      const rows = [...w.containers]
        .filter(([, c]) => c.install === filter)
        .map(([n, c]) =>
          w.stopped.has(n)
            ? `${n}\t${c.spec}\t${c.image}\texited\tExited (0) 1 minute ago`
            : `${n}\t${c.spec}\t${c.image}\trunning\tUp 1 minute (healthy)`,
        );
      return ok(rows.join("\n"));
    }
    if ((a0 === "network" || a0 === "volume") && a1 === "ls") {
      const m = a0 === "network" ? w.networks : w.volumes;
      return ok(
        [...m]
          .filter(([, i]) => i === filter)
          .map(([n]) => n)
          .join("\n"),
      );
    }
    if ((a0 === "network" || a0 === "volume") && a1 === "create") {
      (a0 === "network" ? w.networks : w.volumes).set(last, labelOf(args, "io.ket.install"));
      return ok();
    }
    if ((a0 === "network" || a0 === "volume") && a1 === "rm") {
      (a0 === "network" ? w.networks : w.volumes).delete(last);
      if (last.endsWith("-secrets")) w.files.clear();
      return ok();
    }
    if (a1 === "inspect") {
      const m = a0 === "network" ? w.networks : a0 === "volume" ? w.volumes : w.containers;
      if (args.includes("{{.Config.Image}}")) {
        const c = w.containers.get(last);
        return c ? ok(`${c.image}\n`) : no;
      }
      return a0 !== "image" && m.has(last) ? ok("[]") : no;
    }
    if (a0 === "inspect") return ok(w.crash === last ? "exited 3 - 1 false" : "running 0 healthy");
    if (a0 === "logs") return ok();
    if (a0 === "stop") {
      w.stopped.add(last);
      return ok();
    }
    if (a0 === "start") {
      w.stopped.delete(last);
      return ok();
    }
    if (a0 === "rm") {
      w.containers.delete(last);
      w.stopped.delete(last);
      return ok();
    }
    if (a0 === "image") return ok();
    if (a0 === "run" && a1 === "-d") {
      const name = args[args.indexOf("--name") + 1];
      if (w.containers.has(name)) return { code: 125, out: "", err: "name in use" };
      if (w.failRun === name) return { code: 125, out: "", err: "port is already allocated" };
      w.containers.set(name, {
        spec: labelOf(args, "io.ket.spec"),
        image: last,
        install: labelOf(args, "io.ket.install"),
      });
      return ok();
    }
    if (a0 === "run" && args.includes("df"))
      return ok(
        `Filesystem 1024-blocks Used Available Capacity Mounted on\noverlay 1 1 ${w.freeKb} 1% /\n`,
      );
    if (a0 === "run" && args.includes("true")) {
      const port = Number(args[args.indexOf("-p") + 1].split(":").at(-2));
      return w.busy.has(port)
        ? { code: 125, out: "", err: `Bind for 0.0.0.0:${port} failed: port is already allocated` }
        : ok();
    }
    if (a0 === "run" && args.includes("cat")) return last === "/s/bill.toml" ? ok(w.bill) : no;
    if (a0 === "run" && last.startsWith("touch ")) return ok();
    if (a0 === "run" && args.includes("ls") && args.includes("/v")) return ok(w.data);
    if (a0 === "run" && args.includes("ls")) return ok([...w.files].join("\n"));
    if (a0 === "run" && args.includes("du")) return ok("12M\t/v");
    if (a0 === "run" && args.includes("schema")) return ok(w.schema);
    if (a0 === "run" && args.join(" ").includes("CREATE DATABASE")) return ok();
    if (a0 === "run" && args.includes("-i")) {
      const gone = /rm -f \/s\/(\S+)/.exec(last)?.[1];
      if (gone !== undefined) w.files.delete(gone);
      if (last.startsWith("rm ")) return ok();
      const mark = /: > \/s\/(\S+)/.exec(last)?.[1];
      if (mark !== undefined) w.files.add(mark);
      const file = (/\/s\/([^\s&]+)/.exec(last)?.[1] ?? "").replace(/\.new$/, "");
      w.files.add(file);
      if (file === "bill.toml") w.bill = opts?.input ?? "";
      return ok();
    }
    throw new Error(`fake docker: unhandled ${args.join(" ")}`);
  };
  return { docker, calls };
}

function memIo(files: Record<string, string>): FileIo & { files: Record<string, string> } {
  return {
    files,
    exists: (p) => p in files,
    read: (p) => files[p],
    write: (p, t) => {
      files[p] = t;
    },
  };
}

const CWD = "/work";
const BILL = join(CWD, "bill.toml");

async function cli(argv: string[], w: World, io: FileIo, term: Term = memTerm([])) {
  const f = fakeWorld(w);
  const t = term as Term & { output?: () => string };
  const code = await run(argv, makeUi(term), {}, { docker: f.docker, cwd: CWD, io });
  return { code, calls: f.calls, out: t.output?.() ?? "" };
}

const created = (calls: { args: string[] }[]) =>
  calls
    .filter((c) => c.args[0] === "run" && c.args[1] === "-d")
    .map((c) => c.args[c.args.indexOf("--name") + 1]);

test("--bill installs unattended; a second run with the same bill changes nothing", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  const first = await cli(["--bill", "bill.toml", "--yes"], w, io);
  assert.equal(first.code, 0, first.out);
  assert.deepEqual(created(first.calls), ["ket-clickhouse", "ket"]);
  assert.deepEqual([...w.files].sort(), [
    "KET_CH_PASSWORD",
    "KET_ENCRYPTION_KEYS",
    "KET_SECRET_KEY_BASE",
    "bill.toml",
  ]);
  assert.deepEqual([...w.volumes.keys()].sort(), ["ket-clickhouse", "ket-data", "ket-secrets"]);
  // generated secrets reached docker on stdin only
  assert.ok(first.calls.every((c) => !c.args.join(" ").includes(c.opts?.input ?? "\u0000")));
  const ket = first.calls.find(
    (c) => c.args[1] === "-d" && c.args[c.args.indexOf("--name") + 1] === "ket",
  );
  assert.ok(ket?.args.includes("KET_LOG_LEVEL=debug"));

  const again = await cli(["--bill", "bill.toml", "--yes"], w, io);
  assert.equal(again.code, 0, again.out);
  const changing = again.calls.filter(
    (c) =>
      c.args[1] === "create" ||
      c.args[1] === "-d" ||
      c.args.includes("-i") ||
      ["stop", "rm"].includes(c.args[0]),
  );
  assert.deepEqual(changing, [], "an identical bill creates nothing");
  assert.match(again.out, /ket is up to date/);
});

test("a tag change recreates only the Ket container after the migration check; upgrade rewrites the bill", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  const chBefore = w.containers.get("ket-clickhouse");
  w.schema = "⚠ app DB: 2 pending: 20261201000000, 20261202000000";
  const up = await cli(["upgrade", "--version", "0.2.0", "--yes"], w, io);
  assert.equal(up.code, 0, up.out);
  assert.deepEqual(created(up.calls), ["ket"]);
  assert.equal(w.containers.get("ket")?.image, "ghcr.io/lu2000luk/ket:0.2.0");
  assert.equal(w.containers.get("ket-clickhouse"), chBefore);
  const order = up.calls.map((c) => c.args.slice(0, 2).join(" "));
  assert.ok(order.indexOf("stop -t") < order.indexOf("run -d"));
  const schema = up.calls.find((c) => c.args.includes("schema"));
  assert.ok(schema?.args.includes("ket-secrets:/run/ket-secrets:ro"));
  assert.match(up.out, /2 pending/);
  assert.match(up.out, /going back to the tag 0\.1\.0 is not possible/);
  assert.match(io.files[BILL], /^tag = "0\.2\.0"$/m);
  assert.match(io.files[BILL], /^# Written by ket-setup/, "the rest of the bill is kept");
});

test("a changed database image asks before recreating; removed components are reported, not deleted", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  io.files[BILL] = FIXTURE.replace("25.8.33.6", "25.8.34.1");
  const no = await cli(["--bill", BILL], w, io, memTerm(["n"]));
  assert.equal(no.code, 0, no.out);
  assert.deepEqual(created(no.calls), []);
  assert.match(no.out, /ket-clickhouse kept as it is/);
  const yes = await cli(["--bill", BILL, "--yes"], w, io);
  assert.deepEqual(created(yes.calls), ["ket-clickhouse"]);
  assert.equal(w.containers.get("ket-clickhouse")?.image, "clickhouse/clickhouse-server:25.8.34.1");
  // switch to DuckDB: ClickHouse stays, reported
  io.files[BILL] = FIXTURE.replace(/\[analytics\][^[]*/, '[analytics]\nkind = "duckdb"\n\n');
  const duck = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(duck.code, 0, duck.out);
  assert.ok(w.containers.has("ket-clickhouse"));
  assert.match(duck.out, /ket-clickhouse is not in the bill: left in place/);
  assert.deepEqual(created(duck.calls), ["ket"]);
});

test("missing secrets: generated ones come back, pasted ones need a TTY, the keyring of existing data never", async () => {
  const pasted = FIXTURE.replace(
    'secret_key_base = { secret = "KET_SECRET_KEY_BASE", source = "generated" }',
    'secret_key_base = { secret = "KET_SECRET_KEY_BASE", source = "pasted" }',
  );
  const r = await cli(["--bill", BILL, "--yes"], world(), memIo({ [BILL]: pasted }));
  assert.equal(r.code, 1);
  assert.match(r.out, /KET_SECRET_KEY_BASE is missing .* it was pasted: run on a terminal/);

  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  w.files.delete("KET_CH_PASSWORD");
  const regen = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(regen.code, 0, regen.out);
  assert.match(regen.out, /KET_CH_PASSWORD: missing, generated/);
  assert.ok(w.files.has("KET_CH_PASSWORD"));
  // ClickHouse reads the password file only on create, Ket at boot: both are recreated, not "up to date"
  assert.deepEqual(created(regen.calls), ["ket-clickhouse", "ket"]);
  assert.doesNotMatch(regen.out, /up to date/);
  w.files.delete("KET_ENCRYPTION_KEYS");
  w.data = "app.db";
  const keyring = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(keyring.code, 1);
  assert.match(keyring.out, /the data in ket-data is encrypted with it/);
});

test("names taken by unlabeled objects stop a bill install", async () => {
  const w = world();
  w.volumes.set("ket-data", "");
  const r = await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }));
  assert.equal(r.code, 1);
  assert.match(r.out, /not part of the install ket: volume ket-data/);
  assert.deepEqual(created(r.calls), []);
});

test("status shows containers, volumes with sizes and bill drift", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["status"], w, io)).code, 1, "nothing installed yet");
  await cli(["--bill", BILL, "--yes"], w, io);
  const s = await cli(["status"], w, io);
  assert.equal(s.code, 0);
  assert.match(s.out, /ket-clickhouse {2}Up 1 minute \(healthy\) {2}clickhouse\/clickhouse-server/);
  assert.match(s.out, /volume ket-data {2}12M/);
  assert.match(s.out, /matches the bill/);
  io.files[BILL] = FIXTURE.replace('KET_LOG_LEVEL = "debug"', 'KET_LOG_LEVEL = "info"');
  const drift = await cli(["status"], w, io);
  assert.match(drift.out, /drift: ket: differs from the bill/);
  assert.ok(!drift.out.includes("ket-clickhouse: differs"));
});

test("uninstall removes only the labeled containers and network; volumes only with --volumes and the typed name", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  await cli(["--bill", BILL, "--yes"], w, io);
  w.containers.set("someone-else", { spec: "", image: "x", install: "" });
  w.volumes.set("other-data", "");
  const r = await cli(["uninstall", "--yes"], w, io);
  assert.equal(r.code, 0, r.out);
  assert.deepEqual([...w.containers.keys()], ["someone-else"]);
  assert.equal(w.networks.size, 0);
  assert.deepEqual([...w.volumes.keys()].sort(), [
    "ket-clickhouse",
    "ket-data",
    "ket-secrets",
    "other-data",
  ]);
  assert.match(r.out, /volumes kept: ket-clickhouse, ket-data, ket-secrets/);
  assert.ok(io.files[BILL], "bill.toml is never deleted");
  assert.ok(!r.calls.some((c) => c.args[0] === "image"));

  const wrong = await cli(["uninstall", "--volumes", "--yes"], w, io, memTerm(["nope"]));
  assert.equal(wrong.code, 2, "typing the wrong name and running out of input stops");
  assert.equal(w.volumes.size, 4);
  const v = await cli(["uninstall", "--volumes", "--images"], w, io, memTerm(["ket"]));
  assert.equal(v.code, 0, v.out);
  assert.deepEqual([...w.volumes.keys()], ["other-data"]);
});

test("--bill --dry-run prints the plan without touching docker", async () => {
  const r = await cli(["--bill", BILL, "--dry-run"], world(), memIo({ [BILL]: FIXTURE }));
  assert.equal(r.code, 0, r.out);
  assert.equal(r.calls.length, 0);
  assert.match(r.out, /docker run -d --name ket-clickhouse/);
  assert.match(r.out, /# stdin: secret, not shown/);
  assert.ok(!r.out.includes("<secret>"));
  const missing = await cli(["--bill", "nope.toml"], world(), memIo({}));
  assert.equal(missing.code, 2);
});

test("install step 6 writes bill.toml, and overwrites one only on an explicit yes", async () => {
  const a = fromBill(FIXTURE);
  const io = memIo({});
  const opts = {
    image: a.image,
    setupVersion: "0.1.0",
    dryRun: false,
    yes: false,
    expert: false,
    cwd: CWD,
    io,
  };
  await offerBill(makeUi(memTerm([""])), a, opts);
  assert.match(io.files[BILL], /password = \{ secret = "KET_CH_PASSWORD", source = "generated" \}/);
  assert.deepEqual(fromBill(io.files[BILL]).analytics, a.analytics);
  io.files[BILL] = "mine";
  await offerBill(makeUi(memTerm([""])), a, opts);
  assert.equal(io.files[BILL], "mine");
  await offerBill(makeUi(memTerm(["y"])), a, opts);
  assert.notEqual(io.files[BILL], "mine");
});

test("reconcile: kept containers are skipped, recreated ones are stopped and removed first", () => {
  const a = fromBill(FIXTURE);
  for (const f of Object.keys(a.secrets)) a.secrets[f].value = "v";
  const steps = planInstall(a, "1");
  const spec = (name: string) => {
    const s = steps.find((x) => x.kind === "docker" && x.args.includes(name) && x.args[1] === "-d");
    return s?.kind === "docker"
      ? (s.args.find((x) => x.startsWith("io.ket.spec=")) ?? "").slice(12)
      : "";
  };
  const state: State = {
    networks: new Set(["ket"]),
    volumes: new Set(["ket-data", "ket-secrets", "ket-clickhouse"]),
    containers: new Map([
      ["ket-clickhouse", { spec: spec("ket-clickhouse"), image: "", state: "running", status: "" }],
      ["ket", { spec: "old", image: "", state: "running", status: "" }],
    ]),
    foreign: [],
    secretFiles: new Set(Object.keys(a.secrets)),
  };
  const d = diff(steps, state);
  assert.deepEqual(d, { create: [], recreate: ["ket"], keep: ["ket-clickhouse"], extra: [] });
  const out = reconcileSteps(steps, state, new Set(["ket"])).map((s) =>
    s.kind === "docker" ? s.args.slice(0, 2).join(" ") : `wait ${s.container}`,
  );
  assert.deepEqual(out, ["wait ket-clickhouse", "stop -t", "rm ket", "run -d", "wait ket"]);
});

test("a keyring lost next to an existing volume or a bind path with data is never regenerated", async () => {
  const from = 'kind = "volume"                # volume | existing | bind\nsource = "ket-data"';
  assert.ok(FIXTURE.includes(from));
  for (const storage of [
    'kind = "existing"\nsource = "olddata"',
    'kind = "bind"\nsource = "/srv/ket"',
  ]) {
    const bill = FIXTURE.replace(from, storage);
    const w = world();
    w.volumes.set("olddata", "");
    w.data = "app.db\nwal";
    const r = await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: bill }));
    assert.equal(r.code, 1, r.out);
    assert.match(r.out, /KET_ENCRYPTION_KEYS is missing .* is encrypted with it/);
    assert.deepEqual(created(r.calls), []);
    w.data = "";
    const empty = await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: bill }));
    assert.equal(empty.code, 0, empty.out);
  }
});

const DORIS = FIXTURE.replace(
  /\[analytics\][^[]*/,
  '[analytics]\nkind = "doris"\nmanaged = true\npassword = { secret = "KET_DORIS_PASSWORD", source = "generated" }\n\n',
);

test("managed Doris: the root password bootstrap is idempotent and runs on every reconcile", async () => {
  const w = world();
  const io = memIo({ [BILL]: DORIS });
  w.failRun = "ket";
  const first = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(first.code, 1, "the first run fails after the Doris volumes exist");
  assert.ok(w.volumes.has("ket-doris-fe"));
  delete w.failRun;
  const again = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(again.code, 0, again.out);
  const boot = again.calls.find((c) => c.args.join(" ").includes("CREATE DATABASE"));
  assert.ok(boot, "the bootstrap runs again although the FE volume exists");
  assert.ok(boot.args.includes("ket-secrets:/s:ro"), "the password comes from the secrets volume");
  assert.match(boot.args[boot.args.length - 1], /\$\(cat \/s\/KET_DORIS_PASSWORD\)/);
  assert.match(boot.args[boot.args.length - 1], /\|\| printf .* MYSQL_PWD="\$pw" mysql/);
});

test("a reconcile that fails on an existing install prints no cleanup of its live containers", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  io.files[BILL] = FIXTURE.replace('KET_LOG_LEVEL = "debug"', 'KET_LOG_LEVEL = "info"');
  w.failRun = "ket";
  const r = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(r.code, 1);
  assert.doesNotMatch(r.out, /docker rm -f/);
  assert.match(r.out, /run ket-setup --bill .*bill\.toml again/);
});

test("a stopped container the bill keeps is started again", async () => {
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  w.stopped.add("ket");
  const r = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(r.code, 0, r.out);
  assert.ok(r.calls.some((c) => c.args.join(" ") === "start ket"));
  assert.deepEqual(created(r.calls), []);
});

test("bill secret refs: the file name is the role's, managed credentials are required", () => {
  const cases: [string, RegExp][] = [
    [
      FIXTURE.replace('secret = "KET_CH_PASSWORD"', 'secret = "OTHER"'),
      /\[analytics\] password: secret: must be KET_CH_PASSWORD/,
    ],
    [
      FIXTURE.replace(/^password = .*$/m, ""),
      /\[analytics\] password: the KET_CH_PASSWORD secret is required/,
    ],
    [DORIS.replace(/^password = .*$/m, ""), /the KET_DORIS_PASSWORD secret is required/],
    [
      FIXTURE.replace(
        'KET_LOG_LEVEL = "debug"',
        'KET_SMTP_URL = { secret = "KET_OTHER", source = "pasted" }',
      ),
      /\[env\] KET_SMTP_URL: secret: must be KET_SMTP_URL/,
    ],
    [
      FIXTURE.replace('kind = "sqlite"', 'kind = "postgres"\nurl = { secret = "KET_APP_DB_URL" }'),
      /\[app_db\] password: the postgres-password secret is required/,
    ],
    [FIXTURE.replace(/^encryption_keys = .*$/m, ""), /the KET_ENCRYPTION_KEYS secret is required/],
  ];
  for (const [bill, re] of cases) {
    assert.throws(
      () => fromBill(bill),
      (e: unknown) => e instanceof SetupError && e.exit === 2 && re.test(e.message),
      String(re),
    );
  }
});

test("upgrade without --version never moves to a tag older than the bill's", async () => {
  const w = world();
  const io = memIo({ [BILL]: setBillTag(FIXTURE, "9.0.0") });
  const r = await cli(["upgrade", "--yes"], w, io);
  assert.equal(r.code, 2);
  assert.match(r.out, /tag 9\.0\.0 is newer than this ket-setup .*\n {2}Fix: .*--version/);
  assert.equal(r.calls.length, 0);
  assert.equal(compareTags("0.10.0", "0.9.1"), 1);
  assert.equal(compareTags("v1.0", "1.0.0"), 0);
  assert.equal(compareTags("latest", "1.0.0"), null);
});

// the [app_db] tables `ket migrate` writes (Ket.Migrate.AppDB.bill_update/2) must parse: SQLite takes only `kind`
test("bill: the [app_db] tables ket migrate writes are accepted", () => {
  const migrated = (body: string) => FIXTURE.replace('kind = "sqlite"', body);
  assert.equal(fromBill(migrated('kind = "sqlite"')).appDb.kind, "sqlite");
  for (const kind of ["postgres", "turso"] as const) {
    const a = fromBill(
      migrated(
        `kind = "${kind}"\nmanaged = false\nurl = { secret = "KET_APP_DB_URL", source = "pasted" }`,
      ),
    );
    assert.deepEqual(a.appDb, { kind, managed: false });
  }
  // what ket migrate wrote before the fix: ket-setup refused the whole bill
  assert.throws(
    () => fromBill(migrated('kind = "sqlite"\nmanaged = false\npath = "/var/lib/ket/app.db"')),
    (e: unknown) => e instanceof SetupError && /unknown key/.test(e.message),
  );
});

// --- the hidden [docs] table (30 §13.3, #610) -------------------------------------------------------------------

const DOCS = `${FIXTURE}\n[docs]\nenabled = true\nfeatures = { feedback = false, open_in = true }\n`;
const runOf = (calls: { args: string[] }[], name: string) =>
  calls.find((c) => c.args[1] === "-d" && c.args[c.args.indexOf("--name") + 1] === name)?.args;

test("[docs]: parsed with defaults, the tag follows [image] unless pinned, errors name the key", () => {
  assert.deepEqual([...(billKey("docs", "features").values ?? [])], Object.keys(FEATURES));
  assert.equal(fromBill(FIXTURE).docs, undefined);
  const a = fromBill(DOCS);
  assert.deepEqual(a.docs, {
    enabled: true,
    image: "ghcr.io/lu2000luk/ket-docs:0.1.0",
    pinned: false,
    publishPort: 0,
    memory: "256m",
    features: { feedback: false, open_in: true },
    publicUrl: "",
    editUrl: "",
    versionsUrl: "",
  });
  assert.equal(fromBill(setBillTag(DOCS, "0.3.0")).docs?.image, "ghcr.io/lu2000luk/ket-docs:0.3.0");
  const pinned = `${DOCS}tag = "0.1.5"\nimage = "ghcr.io/me/docs"\n`;
  assert.equal(fromBill(pinned).docs?.image, "ghcr.io/me/docs:0.1.5");
  // upgrade rewrites only [image] tag, even when [docs] comes first
  const body = FIXTURE.slice(FIXTURE.indexOf("[image]"));
  const docsFirst = `schema = 1\nname = "ket"\n\n[docs]\ntag = "0.1.5"\n\n${body}`;
  const moved = fromBill(setBillTag(docsFirst, "0.2.0"));
  assert.equal(moved.image, "ghcr.io/lu2000luk/ket:0.2.0");
  assert.equal(moved.docs?.image, "ghcr.io/lu2000luk/ket-docs:0.1.5");
  // round trip through toBill
  for (const text of [
    DOCS,
    pinned,
    `${DOCS}publish_port = 3100\nedit_url = "https://git.example.com/ket/edit/{ref}/{path}"\nversions_url = "https://docs.example.com"\n`,
  ]) {
    const b = fromBill(text);
    assert.deepEqual(fromBill(toBill(b, "0.1.0", "2026-12-12")), b);
  }
  const broken: [string, RegExp][] = [
    ["features = { nope = true }", /\[docs\] features: unknown switch nope/],
    ['features = { search = "yes" }', /\[docs\] features: search: true or false/],
    ["publish_port = 70000", /\[docs\] publish_port: a port/],
    ['container = "docs"', /\[docs\] container: must be ket-docs/],
    ['memory = "lots"', /\[docs\] memory: a size/],
    ['tag = "bad tag"', /\[docs\] tag: an image tag/],
    ['public_url = "ftp://x"', /\[docs\] public_url: an http/],
    ['versions_url = "docs.example.com"', /\[docs\] versions_url: an http/],
    ["enabled = 1", /\[docs\] enabled: true or false/],
    ['volume = "x"', /\[docs\] volume: unknown key/],
  ];
  for (const [line, re] of broken) {
    const text = `${FIXTURE}\n[docs]\n${line}\n`;
    assert.throws(
      () => fromBill(text),
      (e: unknown) => e instanceof SetupError && e.exit === 2 && re.test(e.message),
      line,
    );
  }
  assert.throws(
    () =>
      fromBill(FIXTURE.replace('KET_LOG_LEVEL = "debug"', 'KET_DOCS_UPSTREAM = "http://x:3000"')),
    /\[env\] KET_DOCS_UPSTREAM: set by the \[docs\] table/,
  );
});

test("[docs] create: the site container next to Ket, read-only, no volume; Ket gets KET_DOCS_UPSTREAM", async () => {
  const w = world();
  const io = memIo({
    [BILL]: `${DOCS}publish_port = 3100\nversions_url = "https://docs.example.com"\n`,
  });
  const r = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(created(r.calls), ["ket-clickhouse", "ket-docs", "ket"]);
  assert.ok(
    r.calls.some((c) => c.args[0] === "pull" && c.args[1] === "ghcr.io/lu2000luk/ket-docs:0.1.0"),
  );
  const docs = runOf(r.calls, "ket-docs") ?? [];
  for (const x of [
    "--read-only",
    "--tmpfs",
    "/tmp",
    "--memory",
    "256m",
    "unless-stopped",
    "io.ket.install=ket",
  ])
    assert.ok(docs.includes(x), x);
  assert.ok(docs.includes("127.0.0.1:3100:3000"));
  assert.ok(
    docs.includes("DOCS_FEATURE_FEEDBACK=false") && docs.includes("DOCS_FEATURE_OPEN_IN=true"),
  );
  assert.ok(docs.includes("DOCS_PUBLIC_URL=http://localhost:8080"));
  assert.ok(docs.includes("DOCS_VERSIONS_URL=https://docs.example.com"));
  assert.ok(!docs.some((x) => x.startsWith("DOCS_EDIT_URL=")), "no edit links by default");
  assert.ok(
    !docs.includes("-v") && !docs.some((x) => x.includes("ket-secrets")),
    "no volume, no secret",
  );
  assert.equal(docs.at(-1), "ghcr.io/lu2000luk/ket-docs:0.1.0");
  assert.ok(runOf(r.calls, "ket")?.includes("KET_DOCS_UPSTREAM=http://ket-docs:3000"));
  assert.ok(
    r.calls.some((c) => c.args[0] === "inspect" && c.args.at(-1) === "ket-docs"),
    "waits for health",
  );
  const again = await cli(["--bill", BILL, "--yes"], w, io);
  assert.deepEqual(created(again.calls), []);
  assert.match(again.out, /ket is up to date/);
  const s = await cli(["status"], w, io);
  assert.match(
    s.out,
    /ket-docs {2}Up 1 minute \(healthy\) {2}ghcr\.io\/lu2000luk\/ket-docs:0\.1\.0/,
  );
  assert.match(s.out, /matches the bill/);
  const dry = await cli(["--bill", BILL, "--dry-run"], world(), io);
  assert.equal(dry.calls.length, 0);
  assert.match(dry.out, /docker run -d --name ket-docs .*--read-only/);
  // the plain bill has no docs container and no KET_DOCS_UPSTREAM
  const plain = await cli(["--bill", BILL, "--dry-run"], world(), memIo({ [BILL]: FIXTURE }));
  assert.doesNotMatch(plain.out, /ket-docs|KET_DOCS_UPSTREAM/);
});

test("[docs] upgrade: a following tag moves with Ket's, a pinned one stays", async () => {
  const w = world();
  const io = memIo({ [BILL]: DOCS });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  const up = await cli(["upgrade", "--version", "0.2.0", "--yes"], w, io);
  assert.equal(up.code, 0, up.out);
  assert.deepEqual(created(up.calls).sort(), ["ket", "ket-docs"]);
  assert.equal(w.containers.get("ket-docs")?.image, "ghcr.io/lu2000luk/ket-docs:0.2.0");
  assert.match(io.files[BILL], /\[docs\]\nenabled = true/, "the rest of the bill is kept");

  const p = world();
  const pio = memIo({ [BILL]: `${DOCS}tag = "0.1.5"\n` });
  assert.equal((await cli(["--bill", BILL, "--yes"], p, pio)).code, 0);
  const docsBefore = p.containers.get("ket-docs");
  const pup = await cli(["upgrade", "--version", "0.2.0", "--yes"], p, pio);
  assert.equal(pup.code, 0, pup.out);
  assert.deepEqual(created(pup.calls), ["ket"]);
  assert.equal(p.containers.get("ket-docs"), docsBefore);
  assert.equal(p.containers.get("ket-docs")?.image, "ghcr.io/lu2000luk/ket-docs:0.1.5");
  assert.match(pio.files[BILL], /^tag = "0\.1\.5"$/m);
});

test("[docs] enabled = false or a removed table stops the container and drops KET_DOCS_UPSTREAM; uninstall removes it", async () => {
  for (const off of [DOCS.replace("enabled = true", "enabled = false"), FIXTURE]) {
    const w = world();
    const io = memIo({ [BILL]: DOCS });
    assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
    io.files[BILL] = off;
    const r = await cli(["--bill", BILL, "--yes"], w, io);
    assert.equal(r.code, 0, r.out);
    assert.ok(r.calls.some((c) => c.args[0] === "stop" && c.args.at(-1) === "ket-docs"));
    assert.ok(w.containers.has("ket-docs"), "kept until uninstall");
    assert.ok(w.stopped.has("ket-docs"));
    assert.deepEqual(created(r.calls), ["ket"]);
    assert.ok(!runOf(r.calls, "ket")?.some((x) => x.startsWith("KET_DOCS_UPSTREAM")));
    assert.match(r.out, /ket-docs: \[docs\] is off, the container is stopped/);
    assert.doesNotMatch(r.out, /ket-docs is not in the bill/);
    const again = await cli(["--bill", BILL, "--yes"], w, io);
    assert.ok(!again.calls.some((c) => c.args[0] === "stop"), "already stopped");
    assert.match((await cli(["status"], w, io)).out, /matches the bill/);
    // enabling it again starts the kept container
    io.files[BILL] = DOCS;
    const on = await cli(["--bill", BILL, "--yes"], w, io);
    assert.deepEqual(created(on.calls), ["ket"]);
    assert.ok(on.calls.some((c) => c.args[0] === "start" && c.args.at(-1) === "ket-docs"));
    const un = await cli(["uninstall", "--yes"], w, io);
    assert.equal(un.code, 0, un.out);
    assert.ok(!w.containers.has("ket-docs"));
  }
});

// --- reruns and half-finished runs (11 §12.5, #124) --------------------------------------------------------------

const NAME = ["--name", "ket"];
const secretsOf = (calls: { args: string[]; opts?: RunOpts }[]) =>
  calls
    .map((c) => /cat > \/s\/([A-Za-z_-]+) /.exec(c.args.at(-1) ?? "")?.[1])
    .filter((x) => x !== undefined);

test("a run cut off after any step is continued by the same command, without asking again", async () => {
  const cuts: [string, (a: string[]) => boolean][] = [
    [
      "the first volume",
      (a) => a[0] === "volume" && a[1] === "create" && a.at(-1) === "ket-secrets",
    ],
    ["the keyring", (a) => (a.at(-1) ?? "").includes("/s/KET_ENCRYPTION_KEYS ")],
    ["ClickHouse", (a) => a[1] === "-d" && a.includes("ket-clickhouse")],
    ["Ket", (a) => a[1] === "-d" && a[a.indexOf("--name") + 1] === "ket"],
  ];
  for (const [what, failOn] of cuts) {
    const w = world();
    w.failOn = failOn;
    const first = await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }));
    assert.equal(first.code, 1, what);
    assert.match(first.out, /To continue from here: ket-setup --bill/, what);
    assert.match(first.out, /docker network rm ket\n/, what);
    delete w.failOn;
    const before = new Set(w.files);
    // the bill came along in the secrets volume, unless that is what failed
    const again =
      what === "the first volume"
        ? await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }))
        : await cli([...NAME, "--yes"], w, memIo({}));
    assert.equal(again.code, 0, `${what}: ${again.out}`);
    assert.deepEqual([...w.containers.keys()].sort(), ["ket", "ket-clickhouse"], what);
    for (const f of secretsOf(again.calls))
      assert.ok(!before.has(f ?? ""), `${what}: ${f} was written twice`);
    assert.ok(["KET_CH_PASSWORD", "KET_ENCRYPTION_KEYS"].every((f) => w.files.has(f)));
    assert.match((await cli(["status"], w, memIo({}))).out, /matches the bill kept in/);
  }
});

test("--rollback removes what a failed new run created, and nothing of an existing install", async () => {
  const w = world();
  w.failRun = "ket";
  const io = memIo({ [BILL]: FIXTURE });
  const r = await cli(["--bill", BILL, "--yes", "--rollback"], w, io);
  assert.equal(r.code, 1);
  assert.match(r.out, /Rolled back/);
  assert.deepEqual([w.containers.size, w.volumes.size, w.networks.size], [0, 0, 0]);
  delete w.failRun;
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  io.files[BILL] = FIXTURE.replace('KET_LOG_LEVEL = "debug"', 'KET_LOG_LEVEL = "info"');
  w.failRun = "ket";
  assert.equal((await cli(["--bill", BILL, "--yes", "--rollback"], w, io)).code, 1);
  assert.equal(w.volumes.size, 3, "data of an install that worked before is never rolled back");
});

test("ket-setup on a complete install checks it; removing it asks for the name", async () => {
  const w = world();
  assert.equal((await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }))).code, 0);
  const again = await cli([...NAME, "--yes"], w, memIo({}));
  assert.equal(again.code, 0, again.out);
  assert.deepEqual(created(again.calls), []);
  assert.match(again.out, /already here and runs ghcr\.io\/lu2000luk\/ket:0\.1\.0/);
  w.stopped.add("ket");
  const repair = await cli(NAME, w, memIo({}), memTerm(["1"]));
  assert.equal(repair.code, 0, repair.out);
  assert.match(repair.out, /ket stopped/);
  assert.ok(!w.stopped.has("ket"));
  const cancel = await cli(NAME, w, memIo({}), memTerm(["4"]));
  assert.equal(cancel.code, 1);
  assert.match(cancel.out, /Nothing was changed/);
  const wrong = await cli(NAME, w, memIo({}), memTerm(["3", "nope"]));
  assert.equal(wrong.code, 2);
  assert.equal(w.volumes.size, 3);
  // removed, then the questions start over
  const over = await cli(NAME, w, memIo({}), memTerm(["3", "ket"]));
  assert.equal(over.code, 2, "no answers left");
  assert.equal(w.volumes.size, 0);
});

test("an install that exists is continued on a host too small for a new one", async () => {
  const w = world();
  w.failRun = "ket";
  assert.equal((await cli([...NAME, "--yes"], w, memIo({}))).code, 1);
  delete w.failRun;
  w.freeKb = 1024 ** 2;
  w.info = { MemTotal: 1024 ** 3 };
  const again = await cli([...NAME, "--yes"], w, memIo({}));
  assert.equal(again.code, 0, again.out);
  assert.ok(w.containers.has("ket"));
  const other = await cli(["--name", "other", "--yes", "--min-memory", "0"], w, memIo({}));
  assert.equal(other.code, 1);
  assert.match(other.out, /1\.0 GiB free on Docker's disk/);
});

test("an install cut off in Ket's first boot still asks for the owner when it is continued", async () => {
  const cut = async () => {
    const w = world();
    w.crash = "ket";
    assert.equal((await cli([...NAME, "--yes"], w, memIo({}))).code, 1);
    assert.ok(w.containers.has("ket") && w.files.has(".ket-setup-owner"));
    delete w.crash;
    return w;
  };
  const w = await cut();
  const owner = ["1", "y", "me@example.com", "a-long-password!", "n"];
  const r = await cli(NAME, w, memIo({}), memTerm(owner));
  assert.equal(r.code, 0, r.out);
  const exec = r.calls.find((c) => c.args[0] === "exec");
  assert.ok(exec?.args.includes("me@example.com"));
  assert.ok(!w.files.has(".ket-setup-owner"));
  // asked once: a later check of the same install does not ask again
  const later = await cli(NAME, w, memIo({}), memTerm(["1"]));
  assert.equal(later.code, 0, later.out);
  // without questions the command is printed
  const yes = await cli([...NAME, "--yes"], await cut(), memIo({}));
  assert.equal(yes.code, 0, yes.out);
  assert.match(yes.out, /docker exec -it ket \/opt\/ket\/bin\/ket-entry admin create/);
});

test("a guided run that stops before its bill is kept does not promise to continue", async () => {
  const w = world();
  w.failOn = (a) => a[0] === "volume" && a[1] === "create";
  const r = await cli([...NAME, "--yes"], w, memIo({}));
  assert.equal(r.code, 1);
  assert.doesNotMatch(r.out, /To continue from here/);
  assert.match(r.out, /docker network rm ket\n/);
  w.failOn = (a) => a[1] === "-d";
  const later = await cli(["--name", "two", "--yes"], w, memIo({}));
  assert.match(later.out, /To continue from here: ket-setup --name two/);
});

test("containers and volumes without a kept bill are never touched under --yes", async () => {
  const w = world();
  w.volumes.set("ket-data", "ket");
  const r = await cli([...NAME, "--yes"], w, memIo({}));
  assert.equal(r.code, 1);
  assert.match(r.out, /keeps no bill .*\n.*Fix: .*ket-setup uninstall --name ket --volumes/);
  assert.ok(w.volumes.has("ket-data"));
});

test("without a bill file: bill prints the kept one, upgrade and status use it", async () => {
  const w = world();
  assert.equal((await cli(["bill"], w, memIo({}))).code, 1);
  assert.equal((await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }))).code, 0);
  const text = (await cli(["bill"], w, memIo({}))).out;
  assert.deepEqual(fromBill(text), fromBill(FIXTURE));
  const io = memIo({});
  const up = await cli(["upgrade", "--version", "0.2.0", "--yes"], w, io);
  assert.equal(up.code, 0, up.out);
  assert.deepEqual(io.files, {}, "no file is left behind");
  assert.equal(fromBill(w.bill).image, "ghcr.io/lu2000luk/ket:0.2.0");
  assert.match((await cli(["status"], w, io)).out, /matches the bill kept in/);
  const none = await cli(["upgrade", "--name", "other"], w, io);
  assert.equal(none.code, 2);
  assert.match(none.out, /keeps no bill/);
});

test("an unfinished restore is never started as an install", async () => {
  const w = world();
  assert.equal((await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }))).code, 0);
  w.files.add(".ket-setup-restore");
  for (const argv of [NAME, ["--bill", BILL, "--yes"]]) {
    const r = await cli(argv, w, memIo({ [BILL]: FIXTURE }));
    assert.equal(r.code, 1);
    assert.match(r.out, /restore that did not finish.*\n.*ket-setup restore --name ket --from/);
  }
});

test("busy ports, a full disk and little memory stop a new install before anything is created", async () => {
  const cases: [(w: World) => void, RegExp, string[]][] = [
    [
      (w) => w.busy.set(8080, ""),
      /port 8080 is in use by another program.*\n.*Fix: find it with/,
      [],
    ],
    [
      (w) => {
        w.containers.set("web", { spec: "", image: "x", install: "" });
        w.busy.set(9090, "web");
      },
      /port 9090 is in use by the container web.*\n.*docker stop web/,
      [],
    ],
    [(w) => (w.freeKb = 1024 ** 2), /1\.0 GiB free on Docker's disk/, ["--min-disk", "0"]],
    [
      (w) => (w.info = { MemTotal: 1024 ** 3 }),
      /Docker has 1\.0 GiB of memory/,
      ["--min-memory", "0.5"],
    ],
  ];
  for (const [set, re, off] of cases) {
    const w = world();
    set(w);
    const r = await cli(["--bill", BILL, "--yes"], w, memIo({ [BILL]: FIXTURE }));
    assert.equal(r.code, 1, r.out);
    assert.match(r.out, re);
    assert.equal(w.volumes.size + w.networks.size, 0);
    if (off.length > 0)
      assert.equal(
        (await cli(["--bill", BILL, "--yes", ...off], w, memIo({ [BILL]: FIXTURE }))).code,
        0,
      );
  }
  // our own container on the port is no conflict: the reconcile recreates it
  const w = world();
  const io = memIo({ [BILL]: FIXTURE });
  assert.equal((await cli(["--bill", BILL, "--yes"], w, io)).code, 0);
  w.busy.set(8080, "ket");
  w.busy.set(9090, "ket");
  io.files[BILL] = FIXTURE.replace('KET_LOG_LEVEL = "debug"', 'KET_LOG_LEVEL = "info"');
  const r = await cli(["--bill", BILL, "--yes"], w, io);
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(created(r.calls), ["ket"]);
});
