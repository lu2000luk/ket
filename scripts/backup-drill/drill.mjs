// The restore drill (08 §7, 13 §8.8, #124): does a backup really bring a lost instance back?
//
//   node scripts/backup-drill/drill.mjs [--events 20000] [--out .drill] [--build] [--keep]
//                                       [--baseline rto.json] [--max-regression 20]
//
// 1. Ket on Postgres and ClickHouse gets data (fixture.exs), stops, and `ket backup check` writes down what it holds.
// 2. `ket backup create` to a file, to a fake R2 and to a fake Hugging Face bucket (Ket.Test.FakeS3).
// 3. Per leg: the containers and their volumes are destroyed, the backup is restored into empty databases, `ket
//    backup check --against` must find the same rows, event checksums, flag evaluations and script deployments, Ket
//    starts, and a new script version deploys. The recovery time (RTO) runs from the first command after the loss
//    until Ket is ready.
//
// Exit code 0: every leg passed; 1: a leg failed. Results go to <out>/result.json. A recovery time more than
// --max-regression percent over --baseline is a warning (and `regressions` in the result), not a failure; a passing
// run without a baseline file writes one. It needs Docker and the image ket:local (--build makes it, or KET_DRILL_IMAGE).
import { spawn } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const COMPOSE = join(root, "deploy/compose/backup-drill.yml");
const VOLUMES = ["ket-data", "pg", "ch"].map((v) => `ket-drill_${v}`);

const PG = "postgres://ket:ket@postgres:5432/ket";
const SOURCE = { app: PG, analytics: "clickhouse" };
/** Where each backup goes and comes back to: the same kinds, both other kinds, and one of each. */
export const LEGS = [
  { name: "file", to: "file:///out/file", app: PG, analytics: "clickhouse" },
  {
    name: "r2",
    to: "r2://drill/ket/drill.ketbak?endpoint=http%3A%2F%2Fr2%3A9000",
    app: "file:/var/lib/ket/app.db",
    analytics: "duckdb",
  },
  {
    name: "hf",
    to: "hf://buckets/drill/ket/drill.ketbak?endpoint=http%3A%2F%2Fhf%3A9000",
    app: PG,
    analytics: "duckdb",
  },
];

/** Legs slower than the baseline by more than `percent`. */
export function regressions(legs, baseline, percent) {
  return legs.flatMap((l) => {
    const before = baseline?.legs?.find((b) => b.name === l.name)?.rto_s;
    if (!before || l.rto_s === undefined || l.rto_s <= before * (1 + percent / 100)) return [];
    const more = Math.round((l.rto_s / before - 1) * 100);
    return [`${l.name}: recovered in ${l.rto_s} s, ${more} % slower than ${before} s`];
  });
}

/** The JSON object a `--json` command printed, maybe after log lines. */
export function jsonOf(out) {
  const at = out.search(/^\{/m);
  if (at < 0) throw new Error(`no JSON in: ${out.trim().slice(-500)}`);
  return JSON.parse(out.slice(at, out.lastIndexOf("}") + 1));
}

/**
 * Runs the drill. `docker(args, env)` resolves to `{code, out, err}`; `now()` is in ms; `files(dir)` lists the paths
 * under a directory. Returns `{ok, legs: [{name, ok, rto_s, restore_s, error?}]}`; the stack is always removed.
 */
export async function drill({ docker, out, events, build, keep, log, now, files, write }) {
  const env = (side) => ({
    DRILL_OUT: out,
    DRILL_EVENTS: String(events),
    DRILL_APP_DB_URL: side.app,
    DRILL_ANALYTICS_DB: side.analytics,
  });
  const run = async (args, side, allowed = [0]) => {
    const r = await docker(args, env(side));
    if (allowed.includes(r.code)) return r;
    const tail = `${r.err}\n${r.out}`.trim().split("\n").slice(-15).join("\n");
    throw new Error(`docker ${args.join(" ")} (exit ${r.code})\n${tail}`);
  };
  const compose = (args, side, allowed) => run(["compose", "-f", COMPOSE, ...args], side, allowed);
  // Ket's CLI in a container of its own, with the server stopped
  const ket = (args, side, allowed) =>
    compose(["run", "--rm", "--no-deps", "-T", "ket", ...args], side, allowed);
  const step = (name, side) =>
    compose(
      [
        "exec",
        "-T",
        "ket",
        "/opt/ket/bin/ket",
        "rpc",
        `System.put_env("DRILL_STEP", "${name}"); Code.eval_file("/drill/fixture.exs")`,
      ],
      side,
    );
  const databases = (side) => [
    ...(side.app === PG ? ["postgres"] : []),
    ...(side.analytics === "clickhouse" ? ["clickhouse"] : []),
  ];
  const up = async (side) => {
    if (databases(side).length > 0) await compose(["up", "-d", "--wait", ...databases(side)], side);
  };
  const destroy = async () => {
    await compose(["rm", "-sfv", "ket", "postgres", "clickhouse"], SOURCE);
    // -f: a leg on SQLite and DuckDB never made the other volumes
    await run(["volume", "rm", "-f", ...VOLUMES], SOURCE);
  };

  const legs = [];
  try {
    if (build) {
      log("building the image");
      await compose(["build", "ket"], SOURCE);
    }
    // what an earlier run that was cut off left behind
    await compose(["down", "-v", "--remove-orphans"], SOURCE);
    // an earlier run's files belong to the image's user: only a container may delete them on native Linux
    const fresh = "rm -rf /out/file && mkdir /out/file && chmod 777 /out/file";
    await compose(
      ["run", "--rm", "--no-deps", "-T", "--user", "0:0", "--entrypoint", "sh", "ket", "-c", fresh],
      SOURCE,
    );
    log("starting Ket on Postgres and ClickHouse");
    await compose(["up", "-d", "--wait", "r2", "hf"], SOURCE);
    await up(SOURCE);
    await compose(["up", "-d", "--wait", "--no-deps", "ket"], SOURCE);
    log(`filling it: ${events} events, flags, a script`);
    await step("fixture", SOURCE);
    await compose(["stop", "ket"], SOURCE);

    // above it a table is only counted: every row of the drill is compared, however many events were asked for
    const max = ["--checksum-max", String(Math.max(1_000_000, events * 2))];
    const report = await ket(["backup", "check", "--json", ...max], SOURCE);
    write("expected.json", JSON.stringify(jsonOf(report.out), null, 2));
    for (const leg of LEGS) {
      log(`backup to ${leg.name}`);
      await ket(["backup", "create", "--to", leg.to, "--encrypt", "keyring"], SOURCE);
    }

    for (const leg of LEGS) {
      const kinds = `${leg.app === PG ? "Postgres" : "SQLite"} and ${leg.analytics}`;
      log(`${leg.name}: destroying everything, restoring into ${kinds}`);
      const r = { name: leg.name, into: kinds, ok: false };
      legs.push(r);
      try {
        await destroy();
        const start = now();
        const seconds = () => Math.round((now() - start) / 100) / 10;
        await up(leg);
        let from = leg.to;
        if (leg.name === "file") {
          const [file, more] = files("file").filter((f) => f.endsWith(".ketbak"));
          if (!file || more) throw new Error("expected one .ketbak file of the file backup");
          from = `/out/file/${file}`;
        }
        await ket(["backup", "restore", from, "--mode", "empty", "--yes", "--json"], leg);
        r.restore_s = seconds();
        const check = await ket(
          ["backup", "check", "--against", "/out/expected.json", "--json", ...max],
          leg,
          [0, 3],
        );
        const problems = jsonOf(check.out).problems;
        if (check.code !== 0 || problems.length > 0)
          throw new Error(`the restored instance differs:\n${problems.join("\n")}`);
        await compose(["up", "-d", "--wait", "--no-deps", "ket"], leg);
        r.rto_s = seconds();
        await step("deploy", leg);
        r.ok = true;
        log(`${leg.name}: passed, ready again after ${r.rto_s} s`);
      } catch (e) {
        r.error = e.message;
        log(`${leg.name}: FAILED\n${e.message}`);
        const logs = await docker(
          ["compose", "-f", COMPOSE, "logs", "--no-color", "--tail", "60", "ket"],
          env(leg),
        );
        log(logs.out.trim());
      }
    }
  } finally {
    if (!keep)
      await docker(["compose", "-f", COMPOSE, "down", "-v", "--remove-orphans"], env(SOURCE));
  }
  return { ok: legs.length === LEGS.length && legs.every((l) => l.ok), events, legs };
}

const realDocker = (args, env) =>
  new Promise((done) => {
    const p = spawn("docker", args, {
      env: { ...process.env, ...env },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let [out, err] = ["", ""];
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    p.on("error", (e) =>
      done({ code: 127, out, err: `${e.message}: is Docker installed and running?` }),
    );
    p.on("close", (code) => done({ code: code ?? 1, out, err }));
  });

async function main() {
  const { values: v } = parseArgs({
    options: {
      events: { type: "string", default: "20000" },
      out: { type: "string", default: join(root, ".drill") },
      baseline: { type: "string" },
      "max-regression": { type: "string", default: "20" },
      build: { type: "boolean", default: false },
      keep: { type: "boolean", default: false },
    },
  });
  const [events, percent] = [Number(v.events), Number(v["max-regression"])];
  if (!Number.isInteger(events) || events < 1 || !(percent >= 0)) {
    console.error(
      "drill: --events takes a whole number from 1, --max-regression a percentage from 0",
    );
    process.exit(2);
  }
  const out = resolve(v.out);
  mkdirSync(out, { recursive: true });
  // the image's user is not this one
  chmodSync(out, 0o777);

  const result = await drill({
    docker: realDocker,
    out,
    events,
    build: v.build,
    keep: v.keep,
    log: (m) => console.log(m),
    now: Date.now,
    files: (dir) =>
      readdirSync(join(out, dir), { recursive: true }).map((f) => f.replaceAll("\\", "/")),
    write: (name, text) => writeFileSync(join(out, name), text),
  }).catch((e) => ({ ok: false, events, legs: [], error: e.message }));

  if (result.error) console.error(result.error);
  const known = v.baseline && existsSync(v.baseline);
  const slower = known
    ? regressions(result.legs, JSON.parse(readFileSync(v.baseline, "utf8")), percent)
    : [];
  result.regressions = slower;
  writeFileSync(join(out, "result.json"), JSON.stringify(result, null, 2));
  for (const s of slower) console.log(`::warning title=backup-drill::${s}`);
  if (v.baseline && !known && result.ok) writeFileSync(v.baseline, JSON.stringify(result, null, 2));
  for (const l of result.legs)
    console.log(
      `${l.ok ? "ok    " : "FAILED"} ${l.name} into ${l.into}${l.rto_s ? `: RTO ${l.rto_s} s` : ""}`,
    );
  process.exit(result.ok ? 0 : 1);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
