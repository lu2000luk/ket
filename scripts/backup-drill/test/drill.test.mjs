// The drill's order and verdicts over a made-up docker: node --test scripts/backup-drill/test/drill.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { drill, jsonOf, LEGS, regressions } from "../drill.mjs";

/** Runs the drill; `answer(line)` may return `{code, out, err}` for a docker command line. */
async function run(answer = () => undefined, events = 5) {
  const calls = [];
  const written = {};
  let clock = 0;
  const result = await drill({
    docker: async (args, env) => {
      const line = args.filter((a) => !a.endsWith("backup-drill.yml")).join(" ");
      calls.push({ line, env });
      clock += 1000;
      const json = line.includes("check")
        ? 'booting\n{\n  "tables": {},\n  "problems": []\n}\n'
        : "";
      return { code: 0, out: json, err: "", ...answer(line, env) };
    },
    out: "/out",
    events,
    build: false,
    keep: false,
    log: () => {},
    now: () => clock,
    files: () => ["instance/2026/12/bkp_1.ketbak"],
    write: (name, text) => (written[name] = text),
  });
  return { result, calls, written, lines: calls.map((c) => c.line) };
}

test("every backup is made before anything is destroyed, and each leg restores into empty databases", async () => {
  const { result, calls, lines, written } = await run();
  assert.equal(result.ok, true);
  assert.ok(written["expected.json"]);
  const at = (re, from = 0) => lines.findIndex((l, i) => i >= from && re.test(l));
  const destroyed = at(/volume rm/);
  assert.equal(
    lines.filter((l, i) => i < destroyed && /backup create/.test(l)).length,
    LEGS.length,
  );
  const emptied = at(/run .*--user 0:0 .*rm -rf \/out\/file/);
  assert.ok(emptied >= 0 && emptied < at(/backup create/), "an earlier run's files are gone");
  assert.ok(at(/stop ket/) < at(/backup check --json/), "nothing writes while the report is taken");
  let from = 0;
  for (const leg of LEGS) {
    const gone = at(/volume rm -f ket-drill_ket-data ket-drill_pg ket-drill_ch/, from);
    const restore = at(/backup restore .* --mode empty/, gone);
    const check = at(/backup check --against \/out\/expected.json/, restore);
    const start = at(/up -d --wait --no-deps ket/, check);
    const deploy = at(/DRILL_STEP", "deploy"/, start);
    assert.ok(
      gone > 0 && gone < restore && restore < check && check < start && start < deploy,
      leg.name,
    );
    assert.equal(calls[restore].env.DRILL_APP_DB_URL, leg.app);
    assert.equal(calls[restore].env.DRILL_ANALYTICS_DB, leg.analytics);
    from = deploy;
  }
  assert.ok(
    lines.some((l) => l.includes("backup restore /out/file/instance/2026/12/bkp_1.ketbak")),
  );
  assert.match(lines.at(-1), /down -v/);
  assert.ok(result.legs.every((l) => l.rto_s > l.restore_s));
  // the leg on SQLite and DuckDB starts no database
  const sqlite = calls.filter((c) => c.env.DRILL_APP_DB_URL.startsWith("file:"));
  assert.ok(sqlite.length > 0 && !sqlite.some((c) => /up .*(postgres|clickhouse)/.test(c.line)));
});

test("every event is compared by checksum, however many there are", async () => {
  const { lines } = await run(undefined, 2_000_000);
  const checks = lines.filter((l) => l.includes("backup check"));
  assert.equal(checks.length, LEGS.length + 1);
  assert.ok(checks.every((l) => l.includes("--checksum-max 4000000")));
});

test("a leg that differs fails the drill, the others still run, and the stack is removed", async () => {
  const { result, lines } = await run((line, env) =>
    line.includes("--against") && env.DRILL_APP_DB_URL.startsWith("file:")
      ? { code: 3, out: '{\n"problems": ["flags: 3 rows expected, 2 found"]\n}' }
      : undefined,
  );
  assert.equal(result.ok, false);
  assert.deepEqual(
    result.legs.map((l) => l.ok),
    [true, false, true],
  );
  assert.match(result.legs[1].error, /3 rows expected, 2 found/);
  assert.match(lines.at(-1), /down -v/);
});

test("a source that does not start ends the drill, with the stack removed", async () => {
  const seen = [];
  await assert.rejects(
    run((line) => {
      seen.push(line);
      return /up -d --wait --no-deps ket/.test(line) ? { code: 1, err: "unhealthy" } : undefined;
    }),
    /unhealthy/,
  );
  assert.match(seen.at(-1), /down -v/);
});

test("recovery times against the baseline", () => {
  const base = {
    legs: [
      { name: "file", rto_s: 100 },
      { name: "r2", rto_s: 100 },
    ],
  };
  const now = [
    { name: "file", rto_s: 119 },
    { name: "r2", rto_s: 130 },
    { name: "hf", rto_s: 9 },
  ];
  assert.deepEqual(regressions(now, base, 20), ["r2: recovered in 130 s, 30 % slower than 100 s"]);
  assert.deepEqual(regressions(now, undefined, 20), []);
  assert.deepEqual(jsonOf('12:00 [info] x\n{\n "a": {"b": 1}\n}\n'), { a: { b: 1 } });
  assert.throws(() => jsonOf("nothing"), /no JSON/);
});
