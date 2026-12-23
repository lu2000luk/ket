import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { parseArgs, run } from "../src/cli.ts";
import type { Docker, RunOpts } from "../src/docker.ts";
import type { FileIo } from "../src/install.ts";
import { headerFacts, jsonOf, keyPlan, keyringValue, parseSource } from "../src/restore.ts";
import { memTerm } from "../src/term.ts";
import { makeUi, SetupError } from "../src/tui.ts";

const here = dirname(fileURLToPath(import.meta.url));
const FIXTURE = readFileSync(join(here, "fixtures/bill.toml"), "utf8");
const CWD = "/work";
const KEY = `${"A".repeat(43)}=`;

const header = (over: Record<string, unknown> = {}) => ({
  format_version: 1,
  header: {
    backupId: "bkp_1",
    ketVersion: "0.1.0",
    createdAt: "2026-12-01T00:00:00Z",
    scope: { kind: "instance" },
    schema: { appDbKind: "postgres", analyticsKind: "clickhouse" },
    encrypted: true,
    auth: "dek",
    contents: { keyring: true },
    encryption: { recipients: [{ type: "passphrase", kdf: {} }] },
    ...over,
  },
});

interface Fake {
  header: unknown;
  restoreCode: number;
  report: unknown;
  keyring: string;
  /** Files of the secrets volume of an earlier, unfinished restore. */
  left?: string[];
  /** The disk is full for as long as `left` is there. */
  full?: boolean;
  /** Files of the data storage, and what a failed restore prints. */
  data?: string;
  err?: string;
}

/** A docker CLI that answers what ket-setup restore runs; nothing exists before. */
function fakeDocker(f: Fake) {
  const calls: { args: string[]; opts?: RunOpts }[] = [];
  const docker: Docker = async (args, opts) => {
    calls.push({ args, opts });
    const ok = (out = "") => ({ code: 0, out, err: "" });
    const [a0, a1] = args;
    if (a0 === "version")
      return ok(JSON.stringify({ Client: { Version: "29.0" }, Server: { Version: "29.0" } }));
    if (a0 === "info" || a0 === "manifest" || a0 === "pull") return ok("{}");
    if (a0 === "volume" && a1 === "ls")
      return ok(f.left === undefined ? "" : "ket-data\nket-secrets");
    if (a0 === "volume" && a1 === "rm") delete f.left;
    if (args.includes("df"))
      return ok(`overlay 1 1 ${f.full && f.left ? 300_000 : 100 * 1024 ** 2} 1% /\n`);
    if (args.includes("ls") && args.includes("/v")) return ok(f.data);
    if (args.includes("ls") && args.includes("/s")) return ok((f.left ?? []).join("\n"));
    if (a0 === "ps") return ok("");
    if (a1 === "inspect") return { code: 1, out: "", err: "No such object" };
    if (a0 === "inspect") return ok("running 0 healthy");
    if (args.includes("inspect") && args.includes("backup"))
      return ok(`booting\n${JSON.stringify(f.header, null, 2)}\n`);
    if (args.includes("restore") && args.includes("backup"))
      return {
        code: f.restoreCode,
        out: `${JSON.stringify(f.report, null, 2)}\n`,
        err: f.restoreCode === 0 ? "" : (f.err ?? "✖ restore_mismatch"),
      };
    if (args.join(" ").includes(".ket-setup-keyring.json")) return ok(f.keyring);
    return ok();
  };
  return { docker, calls };
}

function memIo(files: Record<string, string>): FileIo {
  return {
    exists: (p) => p in files,
    read: (p) => files[p],
    write: (p, t) => {
      files[p] = t;
    },
  };
}

async function cli(
  argv: string[],
  f: Fake,
  input: string[] = [],
  env: Record<string, string> = {},
  files: Record<string, string> = { "/backups/x.ketbak": "" },
) {
  const fd = fakeDocker(f);
  const t = memTerm(input);
  // answers are read line by line, as on a terminal without raw keys
  const code = await run(argv, { ...makeUi(t), tty: true }, env, {
    docker: fd.docker,
    cwd: CWD,
    io: memIo(files),
  });
  return { code, calls: fd.calls, out: t.output(), files };
}

const fake = (over: Partial<Fake> = {}): Fake => ({
  header: header(),
  restoreCode: 0,
  report: { mode: "empty", counts: { rows: 42, tables: 7, objects: 3 }, warnings: ["w1"] },
  keyring: JSON.stringify({ keys: [{ kid: "k9", key: KEY }] }),
  ...over,
});

const idx = (calls: { args: string[] }[], pred: (a: string[]) => boolean) =>
  calls.findIndex((c) => pred(c.args));

test("args: restore takes one source as --from or the argument; its flags belong to restore", () => {
  const a = parseArgs(["restore", "s3://b/k", "--skip-preverify"]);
  assert.ok(typeof a !== "string");
  assert.equal(a.command, "restore");
  assert.equal(a.from, "s3://b/k");
  assert.equal(a.skipPreverify, true);
  const b = parseArgs(["restore", "--from", "file:///x.ketbak", "--bill", "bill.toml"]);
  assert.ok(typeof b !== "string" && b.from === "file:///x.ketbak" && b.bill === "bill.toml");
  assert.equal(parseArgs(["restore", "a", "--from", "b"]), "one backup source");
  assert.match(String(parseArgs(["--health-timeout", "5"])), /10 to 86400/);
  assert.equal(
    (parseArgs(["--health-timeout", "1800"]) as { healthTimeout: number }).healthTimeout,
    1800,
  );
  assert.match(String(parseArgs(["--from", "s3://b/k"])), /belong to restore/);
  assert.match(String(parseArgs(["restore", "a", "b"])), /unexpected argument b/);
});

test("sources: remote URLs, file:// URLs and paths (relative to the working directory)", () => {
  assert.deepEqual(parseSource("hf://buckets/ns/b/k.ketbak", CWD), {
    kind: "remote",
    url: "hf://buckets/ns/b/k.ketbak",
  });
  assert.deepEqual(parseSource("file:///backups/x.ketbak", CWD), {
    kind: "file",
    path: "/backups/x.ketbak",
  });
  assert.deepEqual(parseSource("file:///C:/b/x.ketbak", CWD), {
    kind: "file",
    path: "C:/b/x.ketbak",
  });
  const rel = parseSource("x.ketbak", CWD);
  assert.ok(typeof rel !== "string" && rel.kind === "file" && rel.path.endsWith("x.ketbak"));
  assert.match(String(parseSource("https://x/y", CWD)), /s3:\/\//);
  assert.equal(typeof parseSource("/a,b", CWD), "string");
});

test("keys: the header and the install's keyring decide the passphrase and the keyring source", () => {
  const facts = (over: Record<string, unknown>) => headerFacts(header(over));
  const gen = { value: `k1:${KEY}`, source: "generated" };
  const old = { value: `k2:${KEY}`, source: "pasted" };
  const keyringOnly = facts({
    contents: { keyring: false },
    encryption: { recipients: [{ type: "keyring", kid: "k2" }] },
  });
  assert.throws(
    () => keyPlan(keyringOnly, gen),
    (e: unknown) => {
      return e instanceof SetupError && /paste the keyring/.test(e.fix);
    },
  );
  assert.deepEqual(keyPlan(keyringOnly, old), {
    needPassphrase: false,
    keyringFromBackup: false,
    warning: null,
  });
  const both = facts({
    contents: { keyring: false },
    encryption: { recipients: [{ type: "keyring", kid: "k2" }, { type: "passphrase" }] },
  });
  assert.equal(keyPlan(both, gen).needPassphrase, true);
  assert.match(String(keyPlan(both, gen).warning), /new keyring/);
  const inside = keyPlan(facts({}), gen);
  assert.equal(inside.keyringFromBackup, true);
  assert.equal(inside.needPassphrase, true);
  assert.equal(inside.warning, null);
  const plain = facts({ encrypted: false, auth: "none", encryption: undefined });
  assert.equal(plain.unauthenticated, true);
  assert.equal(keyPlan(plain, gen).needPassphrase, false);
  assert.equal(
    keyringValue(
      JSON.stringify({
        keys: [
          { kid: "a", key: KEY },
          { kid: "b", key: KEY },
        ],
      }),
    ),
    `a:${KEY},b:${KEY}`,
  );
  assert.throws(() => keyringValue("{}"), SetupError);
  assert.deepEqual(jsonOf('log\n{\n  "a": 1\n}\n'), { a: 1 });
  assert.equal(jsonOf("no json"), null);
});

test("restore --yes from a file: databases first, the restore with Ket stopped, the backup's keyring, then Ket", async () => {
  const r = await cli(["restore", "/backups/x.ketbak", "--yes"], fake(), [], {
    KET_BACKUP_PASSPHRASE: "correct horse",
  });
  assert.equal(r.code, 0, r.out);
  const ch = idx(r.calls, (a) => a[1] === "-d" && a.includes("ket-clickhouse"));
  const rs = idx(r.calls, (a) => a.includes("restore") && a.includes("backup"));
  const ket = idx(r.calls, (a) => a[1] === "-d" && a[a.indexOf("--name") + 1] === "ket");
  assert.ok(ch >= 0 && ch < rs && rs < ket, `order ${ch} ${rs} ${ket}`);
  const restore = r.calls[rs];
  assert.ok(
    restore.args.includes(
      "type=bind,source=/backups/x.ketbak,target=/restore/backup.ketbak,readonly",
    ),
  );
  for (const flag of ["--mode", "empty", "--yes", "--keyring-out", "/restore/backup.ketbak"])
    assert.ok(restore.args.includes(flag), flag);
  assert.ok(restore.args.includes("KET_BACKUP_PASSPHRASE"));
  assert.ok(!restore.args.join(" ").includes("correct horse"), "the passphrase is never on argv");
  assert.equal(restore.opts?.env?.KET_BACKUP_PASSPHRASE, "correct horse");
  assert.ok(restore.args.includes("ket-secrets:/run/ket-secrets:ro"));
  // the keyring goes to the secrets volume, never the data volume; deleted only after KET_ENCRYPTION_KEYS is written
  const out = restore.args[restore.args.indexOf("--keyring-out") + 1];
  assert.equal(out, "/run/ket-setup-keyring/.ket-setup-keyring.json");
  assert.ok(restore.args.includes("ket-secrets:/run/ket-setup-keyring"));
  const prep = idx(r.calls, (a) => a.join(" ").includes(": > /s/.ket-setup-keyring.json"));
  const read = idx(r.calls, (a) => a.at(-1) === "cat /s/.ket-setup-keyring.json");
  const drop = idx(r.calls, (a) => a.at(-1) === "rm -f /s/.ket-setup-keyring.json");
  const kw = r.calls.findLastIndex((c) =>
    c.args.join(" ").includes("cat > /s/KET_ENCRYPTION_KEYS"),
  );
  assert.ok(
    prep >= 0 && prep < rs && rs < read && read < kw && kw < drop,
    `${prep} ${read} ${kw} ${drop}`,
  );
  // the backup's keyring replaced the generated one, on stdin
  const keys = r.calls.filter((c) => c.args.join(" ").includes("cat > /s/KET_ENCRYPTION_KEYS"));
  assert.equal(keys.length, 2);
  assert.equal(keys[1].opts?.input, `k9:${KEY}`);
  assert.ok(
    r.calls.every((c) => c.args[0] !== "exec"),
    "no owner account: the backup has its members",
  );
  assert.match(r.out, /Restored 42 rows in 7 tables, 3 objects/);
  assert.match(r.out, /w1/);
  assert.match(r.files[join(CWD, "bill.toml")] ?? "", /KET_ENCRYPTION_KEYS", source = "pasted"/);
});

test("restore from S3: credentials asked and passed by env; a verification mismatch stops before Ket", async () => {
  const f = fake({
    restoreCode: 3,
    report: { mismatches: [{ table: "flags", reason: "count 3 ≠ 4" }] },
    header: header({
      contents: { keyring: false },
      encryption: { recipients: [{ type: "keyring", kid: "k1" }, { type: "passphrase" }] },
    }),
  });
  const r = await cli(["restore", "--from", "s3://bk/ket/x.ketbak?region=eu", "--yes"], f, [
    "AKID",
    "s3cret",
    "pass phrase",
  ]);
  assert.equal(r.code, 3, r.out);
  const inspect = r.calls.find((c) => c.args.includes("inspect") && c.args.includes("backup"));
  assert.equal(inspect?.opts?.env?.KET_BACKUP_SECRET_ACCESS_KEY, "s3cret");
  const restore = r.calls.find((c) => c.args.includes("restore") && c.args.includes("backup"));
  assert.equal(restore?.opts?.env?.KET_BACKUP_PASSPHRASE, "pass phrase");
  assert.ok(!restore?.args.join(" ").includes("s3cret"));
  assert.ok(!restore?.args.includes("--keyring-out"));
  assert.ok(
    r.calls.every((c) => !(c.args[1] === "-d" && c.args[c.args.indexOf("--name") + 1] === "ket")),
  );
  assert.match(r.out, /flags: count 3 ≠ 4/);
  assert.match(r.out, /verification found a mismatch/);
  assert.match(r.out, /docker rm -f ket-clickhouse/);
});

test("a failed restore deletes the backup's keyring file", async () => {
  const r = await cli(
    ["restore", "/backups/x.ketbak", "--yes"],
    fake({ restoreCode: 3, report: {} }),
    [],
    {
      KET_BACKUP_PASSPHRASE: "p",
    },
  );
  assert.equal(r.code, 3, r.out);
  assert.ok(r.calls.some((c) => c.args.at(-1) === "rm -f /s/.ket-setup-keyring.json"));
});

test("an unencrypted header MAC'd with the keyring needs that keyring before anything is created", async () => {
  const h = header({ encrypted: false, auth: "keyring:k2", encryption: undefined });
  assert.equal(headerFacts(h).authKid, "k2");
  assert.throws(
    () => keyPlan(headerFacts(h), { value: `k1:${KEY}`, source: "generated" }),
    /authenticated with the keyring \(kid k2\)/,
  );
  assert.equal(
    keyPlan(headerFacts(h), { value: `k2:${KEY}`, source: "pasted" }).needPassphrase,
    false,
  );
  const r = await cli(["restore", "/backups/x.ketbak", "--yes"], fake({ header: h }));
  assert.equal(r.code, 1);
  assert.match(r.out, /kid k2/);
  assert.ok(r.calls.every((c) => c.args[1] !== "create" && c.args[1] !== "-d"));
});

test("a keyring-only backup with a generated keyring fails before anything is created", async () => {
  const f = fake({
    header: header({
      contents: { keyring: false },
      encryption: { recipients: [{ type: "keyring", kid: "k2" }] },
    }),
  });
  const r = await cli(["restore", "/backups/x.ketbak", "--yes"], f);
  assert.equal(r.code, 1);
  assert.match(r.out, /paste the keyring/);
  assert.ok(r.calls.every((c) => c.args[1] !== "create" && c.args[1] !== "-d"));
});

test("an unauthenticated backup needs --accept-unauthenticated under --yes", async () => {
  const f = fake({ header: header({ encrypted: false, auth: "none", encryption: undefined }) });
  const no = await cli(["restore", "/backups/x.ketbak", "--yes"], f);
  assert.equal(no.code, 2);
  const yes = await cli(["restore", "/backups/x.ketbak", "--yes", "--accept-unauthenticated"], f);
  assert.equal(yes.code, 0, yes.out);
  const restore = yes.calls.find((c) => c.args.includes("restore") && c.args.includes("backup"));
  assert.ok(restore?.args.includes("--accept-unauthenticated"));
});

test("restore --bill --dry-run prints the plan with the restore command and touches nothing", async () => {
  const r = await cli(
    ["restore", "--from", "r2://acc/bk/x.ketbak", "--bill", "bill.toml", "--dry-run"],
    fake(),
    [],
    {},
    { [join(CWD, "bill.toml")]: FIXTURE },
  );
  assert.equal(r.code, 0, r.out);
  assert.equal(r.calls.length, 0);
  const lines = r.out.split("\n");
  const rs = lines.findIndex((l) => l.includes("backup restore r2://acc/bk/x.ketbak --mode empty"));
  const ket = lines.findIndex((l) => l.startsWith("docker run -d --name ket "));
  const ch = lines.findIndex((l) => l.startsWith("docker run -d --name ket-clickhouse"));
  assert.ok(ch >= 0 && ch < rs && rs < ket, r.out);
  assert.ok(lines[rs].includes("ghcr.io/lu2000luk/ket:"), "the bill's image");
});

test("a missing file source is a usage error", async () => {
  const r = await cli(["restore", "/nope.ketbak", "--yes"], fake(), [], {}, {});
  assert.equal(r.code, 2);
  assert.equal(r.calls.length, 0);
});

test("restore --bill honours [docs]: the site image is pulled and its container runs next to Ket", async () => {
  const bill = `${FIXTURE}\n[docs]\nenabled = true\n`;
  const r = await cli(
    ["restore", "/backups/x.ketbak", "--bill", "bill.toml", "--yes"],
    fake(),
    [],
    {
      KET_BACKUP_PASSPHRASE: "correct horse",
    },
    { "/backups/x.ketbak": "", [join(CWD, "bill.toml")]: bill },
  );
  assert.equal(r.code, 0, r.out);
  assert.ok(
    r.calls.some((c) => c.args[0] === "pull" && c.args[1] === "ghcr.io/lu2000luk/ket-docs:0.1.0"),
  );
  const docs = idx(r.calls, (a) => a[1] === "-d" && a[a.indexOf("--name") + 1] === "ket-docs");
  const ket = idx(r.calls, (a) => a[1] === "-d" && a[a.indexOf("--name") + 1] === "ket");
  assert.ok(docs >= 0 && docs < ket, `${docs} ${ket}`);
  assert.ok(r.calls[ket].args.includes("KET_DOCS_UPSTREAM=http://ket-docs:3000"));
  assert.match(
    r.out,
    /Docs site {4}ghcr\.io\/lu2000luk\/ket-docs:0\.1\.0 at http:\/\/localhost:8080\/docs/,
  );
});

test("a restore is marked until it is verified; running it again replaces an unfinished one", async () => {
  const env = { KET_BACKUP_PASSPHRASE: "p" };
  const f = fake({ left: [".ket-setup-restore", "KET_CH_PASSWORD"] });
  const no = await cli(["restore", "/backups/x.ketbak", "--name", "ket"], f, ["n"], env);
  assert.notEqual(no.code, 0);
  assert.ok(f.left, "nothing is removed without a yes");
  const r = await cli(["restore", "/backups/x.ketbak", "--yes"], f, [], env);
  assert.equal(r.code, 0, r.out);
  assert.match(r.out, /An earlier restore of ket did not finish/);
  const gone = idx(r.calls, (a) => a.join(" ") === "volume rm ket-data");
  const vol = idx(r.calls, (a) => a[0] === "volume" && a[1] === "create");
  const mark = idx(r.calls, (a) => a.at(-1) === "cat > /s/.ket-setup-restore");
  const load = idx(r.calls, (a) => a.includes("restore") && a.includes("backup"));
  const lift = idx(r.calls, (a) => (a.at(-1) ?? "").endsWith("&& rm -f /s/.ket-setup-restore"));
  const ket = idx(r.calls, (a) => a[1] === "-d" && a[a.indexOf("--name") + 1] === "ket");
  const order = [gone, vol, mark, load, lift, ket];
  assert.ok(gone >= 0 && order.every((x, i) => i === 0 || order[i - 1] < x), order.join(" "));
  assert.match(r.calls[lift].opts?.input ?? "", /KET_ENCRYPTION_KEYS", source = "pasted"/);
});

test("a restore that filled the disk is cleared before the free space is checked", async () => {
  const f = fake({ left: [".ket-setup-restore"], full: true });
  const r = await cli(["restore", "/backups/x.ketbak", "--yes"], f, [], {
    KET_BACKUP_PASSPHRASE: "p",
  });
  assert.equal(r.code, 0, r.out);
  const gone = idx(r.calls, (a) => a.join(" ") === "volume rm ket-data");
  assert.ok(gone >= 0 && gone < idx(r.calls, (a) => a.includes("df")));
});

test("data of an earlier restore outside the install is named with the command that empties it", async () => {
  const run = (bill: string, over: Partial<Fake>) =>
    cli(
      ["restore", "/backups/x.ketbak", "--bill", "bill.toml", "--yes"],
      fake(over),
      ["postgres://u:p@db/ket"],
      { KET_BACKUP_PASSPHRASE: "p" },
      { "/backups/x.ketbak": "", [join(CWD, "bill.toml")]: bill },
    );
  const bind = FIXTURE.replace(
    /kind = "volume".*\nsource = "ket-data"/,
    'kind = "bind"\nsource = "/srv/ket"',
  );
  assert.notEqual(bind, FIXTURE);
  const held = await run(bind, { data: "app.db\nobjects" });
  assert.equal(held.code, 1, held.out);
  assert.match(held.out, /the directory \/srv\/ket already holds app\.db/);
  assert.match(held.out, /source=\/srv\/ket,target=\/v --entrypoint find .* -delete/);
  assert.ok(held.calls.every((c) => c.args[1] !== "create" && c.args[1] !== "-d"));
  assert.equal((await run(bind, { data: "lost+found" })).code, 0);

  const pg = FIXTURE.replace(
    'kind = "sqlite"',
    'kind = "postgres"\nmanaged = false\nurl = { secret = "KET_APP_DB_URL", source = "pasted" }',
  );
  const refused = {
    restoreCode: 2,
    err: "✖ empty mode needs a target without orgs: use replace, or a fresh install",
  };
  const r = await run(pg, { ...refused, left: [".ket-setup-restore"] });
  assert.equal(r.code, 2, r.out);
  assert.match(r.out, /may have left data that ket-setup cannot remove/);
  assert.match(r.out, /Fix: .*KET_APP_DB_URL: psql .*DROP SCHEMA public CASCADE/);
  assert.doesNotMatch(r.out, /check the source address/);
});
