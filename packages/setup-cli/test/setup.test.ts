import assert from "node:assert/strict";
import { createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { PassThrough } from "node:stream";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { render } from "../scripts/gen-env.ts";
import { fromBill, toBill } from "../src/bill.ts";
import { parseArgs, run } from "../src/cli.ts";
import type { Docker, RunOpts } from "../src/docker.ts";
import {
  apply,
  checkDocker,
  checkImage,
  cleanupCommands,
  install,
  preflight,
  redacted,
  stepFix,
} from "../src/install.ts";
import {
  type AnalyticsKind,
  type Answers,
  type AppDbKind,
  defaultAnalytics,
  IMAGES,
  validAbsPath,
  validHttpUrl,
  validKeyBase,
  validKeyring,
  validVolume,
} from "../src/model.ts";
import { ketEnv, planInstall } from "../src/plan.ts";
import { type AskCtx, ask, halfMemory, summary } from "../src/questions.ts";
import { genKeyBase, genKeyring, genLibsqlAuth } from "../src/secrets.ts";
import { memTerm, nodeTerm, type Term } from "../src/term.ts";
import { makeUi, SetupError } from "../src/tui.ts";

const here = dirname(fileURLToPath(import.meta.url));

function fakeDocker(
  handler: (args: string[], opts?: RunOpts) => { code?: number; out?: string; err?: string },
) {
  const calls: { args: string[]; opts?: RunOpts }[] = [];
  const docker: Docker = async (args, opts) => {
    calls.push({ args, opts });
    const r = handler(args, opts);
    return { code: r.code ?? 0, out: r.out ?? "", err: r.err ?? "" };
  };
  return { docker, calls };
}

function answers(
  kind: AnalyticsKind,
  managed: boolean,
  app: AppDbKind,
  appManaged: boolean,
): Answers {
  const analytics = { ...defaultAnalytics(kind), managed: kind === "duckdb" ? false : managed };
  if (kind === "clickhouse" && !managed) analytics.url = "http://ch.internal:8123";
  if (kind === "doris" && !managed) analytics.host = "doris.internal";
  if (kind === "doris" && managed) analytics.host = "172.28.0.10";
  const secrets: Answers["secrets"] = {
    KET_SECRET_KEY_BASE: { value: "s3cr3t".repeat(15), source: "generated" },
    KET_ENCRYPTION_KEYS: { value: "k1:s3cr3tring", source: "generated" },
  };
  if (kind === "clickhouse") secrets.KET_CH_PASSWORD = { value: "s3cr3tch", source: "generated" };
  if (kind === "doris") secrets.KET_DORIS_PASSWORD = { value: "s3cr3tdoris", source: "generated" };
  if (app !== "sqlite")
    secrets.KET_APP_DB_URL = { value: "postgres://ket:s3cr3tpg@h/ket", source: "generated" };
  if (app === "postgres" && appManaged)
    secrets["postgres-password"] = { value: "s3cr3tpg", source: "generated" };
  if (app === "turso" && appManaged)
    secrets["libsql-jwt-key.pem"] = { value: "s3cr3tpem", source: "generated" };
  return {
    name: "ket",
    image: "ghcr.io/o/ket:1.0.0",
    analytics,
    appDb: { kind: app, managed: app !== "sqlite" && appManaged },
    storage: { kind: "volume", source: "ket-data" },
    publicPort: 8080,
    adminPort: 9090,
    adminBind: "127.0.0.1",
    publishDb: false,
    publicUrl: "http://localhost:8080",
    secrets,
    env: {},
    images: { ...IMAGES },
    admin: null,
  };
}

const combos: [AnalyticsKind, boolean, AppDbKind, boolean][] = [];
for (const k of ["clickhouse", "duckdb", "doris"] as AnalyticsKind[]) {
  for (const m of k === "duckdb" ? [false] : [true, false]) {
    for (const app of ["sqlite", "turso", "postgres"] as AppDbKind[]) {
      for (const am of app === "sqlite" ? [false] : [true, false]) combos.push([k, m, app, am]);
    }
  }
}

test("plan: every analytics × app-DB combination, managed and existing", () => {
  assert.equal(combos.length, 25);
  for (const [k, m, app, am] of combos) {
    const a = answers(k, m, app, am);
    const steps = planInstall(a, "1.0.0");
    const where = `${k}/${m}/${app}/${am}`;
    const docker = steps.filter((s) => s.kind === "docker");
    for (const s of docker) {
      // secrets travel on stdin only
      assert.ok(
        !s.args.join(" ").includes("s3cr3t"),
        `${where}: secret on argv: ${s.args.join(" ")}`,
      );
      const [verb, sub] = s.args;
      if ((verb === "network" || verb === "volume") && sub === "create") {
        assert.ok(s.args.includes("io.ket.install=ket"), `${where}: unlabeled ${s.args.join(" ")}`);
      }
      if (verb === "run" && s.args[1] === "-d") {
        assert.ok(s.args.includes("io.ket.setup-version=1.0.0"));
        assert.ok(s.args.includes("--health-cmd"));
      }
    }
    const containers = docker
      .filter((s) => s.args[0] === "run" && s.args[1] === "-d")
      .map((s) => s.args[s.args.indexOf("--name") + 1]);
    const want = ["ket"];
    if (k === "clickhouse" && m) want.unshift("ket-clickhouse");
    if (k === "doris" && m) want.unshift("ket-doris-fe", "ket-doris-be");
    if (app === "postgres" && am) want.splice(want.length - 1, 0, "ket-postgres");
    if (app === "turso" && am) want.splice(want.length - 1, 0, "ket-libsql");
    assert.deepEqual(containers, want, where);
    const secretFiles = docker.filter((s) => s.input !== undefined && s.args[0] === "run").length;
    assert.equal(secretFiles, Object.keys(a.secrets).length, where);
    const last = steps[steps.length - 1];
    assert.ok(last.kind === "healthy" && last.container === "ket", where);
    // the network comes first, Ket last before the readiness wait
    assert.deepEqual(docker[0].args.slice(0, 2), ["network", "create"]);
    const env = ketEnv(a);
    assert.equal(env.KET_ANALYTICS_DB, k);
    assert.equal(env.KET_SECRETS_DIR, "/run/ket-secrets");
    assert.ok(!Object.values(env).some((v) => v.includes("s3cr3t")), where);
  }
});

test("plan: managed Doris gets fixed addresses on its own subnet and its root password from the secrets volume", () => {
  const steps = planInstall(answers("doris", true, "sqlite", false), "1.0.0");
  const net = steps[0];
  assert.ok(
    net.kind === "docker" &&
      net.args.includes("172.28.0.0/24") &&
      net.args.includes("172.28.0.128/25"),
  );
  const pw = steps.find((s) => s.kind === "docker" && s.label.startsWith("Doris root"));
  assert.ok(pw && pw.kind === "docker" && pw.args.at(-1)?.includes("$(cat /s/KET_DORIS_PASSWORD)"));
  assert.ok(pw.input === undefined && !pw.args.join(" ").includes("s3cr3t"));
  const env = ketEnv(answers("doris", true, "sqlite", false));
  assert.equal(env.KET_DORIS_URL, "mysql://172.28.0.10:9030/ket");
  assert.equal(env.KET_DORIS_HTTP_URL, "http://172.28.0.10:8030");
});

test("plan: existing ClickHouse URL gets the database, publishDb binds loopback, bind mounts", () => {
  const a = answers("clickhouse", false, "sqlite", false);
  assert.equal(ketEnv(a).KET_CH_URL, "http://ch.internal:8123/ket");
  const b = answers("clickhouse", true, "postgres", true);
  b.publishDb = true;
  b.storage = { kind: "bind", source: "/srv/ket" };
  const run = planInstall(b, "1")
    .filter((s) => s.kind === "docker")
    .map((s) => (s.kind === "docker" ? s.args.join(" ") : ""));
  assert.ok(run.some((l) => l.includes("-p 127.0.0.1:8123:8123")));
  assert.ok(run.some((l) => l.includes("-p 127.0.0.1:5432:5432")));
  assert.ok(run.some((l) => l.includes("type=bind,source=/srv/ket,target=/var/lib/ket")));
  assert.ok(!run.some((l) => l.includes("volume create") && l.endsWith(" /srv/ket")));
});

test("tui: numbered select, defaults, validation retries and end of input", async () => {
  const t = memTerm(["", "9", "2", "nope", "y", "", "bad name!", "good"]);
  const ui = makeUi(t);
  const choices = [
    { value: "a", label: "A" },
    { value: "b", label: "B" },
  ];
  assert.equal(await ui.select("pick", choices, "b"), "b");
  assert.equal(await ui.select("pick", choices), "b");
  assert.equal(await ui.confirm("sure?", false), true);
  assert.equal(await ui.text("name", { def: "ket" }), "ket");
  const v = await ui.text("name", { validate: (x) => (/^[a-z]+$/.test(x) ? null : "letters") });
  assert.equal(v, "good");
  await assert.rejects(ui.text("more"), (e: unknown) => e instanceof SetupError && e.exit === 2);
  const out = t.output();
  assert.match(out, /pick a number from 1 to 2/);
  assert.match(out, /answer y or n/);
  assert.match(out, /✖ letters/);
  assert.ok(!out.includes("\u001b["), "no colors without a TTY");
});

/**
 * A non-TTY terminal that answers by prompt: the first unused [text, answer] pair whose text appears in the
 * output since the last read; every other prompt gets "" (its default).
 */
function scripted(pairs: [string, string][]) {
  let out = "";
  let mark = 0;
  let reads = 0;
  const left = pairs.slice();
  const t: Term & { output: () => string } = {
    tty: false,
    color: false,
    echo: true,
    write: (s) => {
      out += s;
    },
    key: () => Promise.reject(new Error("no keys")),
    line: async () => {
      if (++reads > 500) return null;
      const seen = out.slice(mark);
      mark = out.length;
      const i = left.findIndex(([p]) => seen.includes(p));
      return i < 0 ? "" : left.splice(i, 1)[0][1];
    },
    raw: () => {},
    output: () => out,
  };
  return t;
}

const NO_OWNER: [string, string] = ["Create the first owner", "n"];

function ctx(pairs: [string, string][], over: Partial<AskCtx> = {}) {
  const t = scripted(pairs);
  const c: AskCtx = {
    ui: makeUi(t),
    image: "ghcr.io/o/ket:1",
    expert: false,
    memBytes: 16 * 1024 ** 3,
    check: async () => null,
    mapCount: async () => 3_000_000,
    ...over,
  };
  return { c, t };
}

test("ask: all defaults give managed ClickHouse, SQLite, generated secrets", async () => {
  const a = await ask(ctx([NO_OWNER]).c);
  assert.equal(a.name, "ket");
  assert.equal(a.analytics.kind, "clickhouse");
  assert.equal(a.analytics.managed, true);
  assert.equal(a.analytics.memory, "8g");
  assert.equal(a.appDb.kind, "sqlite");
  assert.deepEqual(Object.keys(a.secrets).sort(), [
    "KET_CH_PASSWORD",
    "KET_ENCRYPTION_KEYS",
    "KET_SECRET_KEY_BASE",
  ]);
  assert.equal(validKeyring(a.secrets.KET_ENCRYPTION_KEYS.value), null);
  assert.equal(a.publicUrl, "http://localhost:8080");
  assert.equal(a.admin, null);
  assert.ok(summary(a).some((l) => l.includes("KET_CH_PASSWORD: generated")));
  assert.ok(!summary(a).join("\n").includes(a.secrets.KET_SECRET_KEY_BASE.value));
});

test("ask: existing ClickHouse loops back on a failed connection test", async () => {
  let tries = 0;
  const { c, t } = ctx(
    [
      ["Install name", "prod"],
      ["Is it already running", "2"],
      ["ClickHouse URL", "http://bad:8123"],
      ["ClickHouse password", "pw1"],
      ["Database", "ket"],
      ["Cluster", ""],
      ["Change the connection details", "y"],
      ["ClickHouse URL", "http://ch:8123"],
      ["ClickHouse user", "ket"],
      ["ClickHouse password", "pw2"],
      ["Database", "analytics"],
      ["Cluster", "cluster1"],
      NO_OWNER,
    ],
    {
      check: async (k) => {
        tries++;
        return k.kind === "clickhouse" && k.url.startsWith("http://bad")
          ? "unreachable: nxdomain"
          : null;
      },
    },
  );
  const a = await ask(c);
  assert.equal(tries, 2);
  assert.equal(a.name, "prod");
  assert.equal(a.analytics.url, "http://ch:8123");
  assert.equal(a.analytics.cluster, "cluster1");
  assert.deepEqual(a.secrets.KET_CH_PASSWORD, { value: "pw2", source: "pasted" });
  assert.equal(ketEnv(a).KET_CH_URL, "http://ch:8123/analytics");
  assert.equal(ketEnv(a).KET_CH_CLUSTER, "cluster1");
  assert.match(t.output(), /unreachable: nxdomain/);
  assert.ok(!t.output().includes("pw2"));
});

test("ask: existing Doris and Postgres build their URLs and pass the connection tests", async () => {
  const checks: string[] = [];
  const { c } = ctx(
    [
      ["Analytics database", "3"],
      ["Is it already running", "2"],
      ["Doris FE host", "doris.lan"],
      ["Doris password", "dp"],
      ["Replication", "3"],
      ["App database", "3"],
      ["Is it already running", "2"],
      ["Postgres host", "pg.lan"],
      ["User", "app"],
      ["Password", "p@ss/word"],
      NO_OWNER,
    ],
    {
      check: async (k) => {
        checks.push(k.kind === "app" ? k.url : `${k.kind}`);
        return null;
      },
    },
  );
  const a = await ask(c);
  assert.equal(a.analytics.replication, 3);
  assert.equal(ketEnv(a).KET_DORIS_URL, "mysql://doris.lan:9030/ket");
  assert.equal(ketEnv(a).KET_DORIS_USER, "root");
  assert.deepEqual(a.secrets.KET_DORIS_PASSWORD, { value: "dp", source: "pasted" });
  assert.equal(
    a.secrets.KET_APP_DB_URL.value,
    "postgres://app:p%40ss%2Fword@pg.lan:5432/ket?ssl=true",
  );
  assert.deepEqual(checks, ["doris", "postgres://app:p%40ss%2Fword@pg.lan:5432/ket?ssl=true"]);
});

test("ask: a low vm.max_map_count warns before managed Doris, the operator can switch to DuckDB", async () => {
  const { c, t } = ctx(
    [
      ["Analytics database", "3"],
      ["Continue with Doris anyway", "n"],
      ["Analytics database", "2"],
      NO_OWNER,
    ],
    { mapCount: async () => 65530 },
  );
  const a = await ask(c);
  assert.equal(a.analytics.kind, "duckdb");
  assert.match(t.output(), /vm\.max_map_count is 65530/);
  assert.match(t.output(), /sysctl -w vm\.max_map_count=2000000/);
});

test("ask: managed Turso and Postgres generate their credentials", async () => {
  const turso = await ask(ctx([["Analytics database", "2"], ["App database", "2"], NO_OWNER]).c);
  assert.equal(turso.appDb.kind, "turso");
  assert.equal(turso.appDb.managed, true);
  assert.match(
    turso.secrets.KET_APP_DB_URL.value,
    /^libsql:\/\/ket-libsql:8080\?authToken=[\w-]+\.[\w-]+\.[\w-]+&tls=false$/,
  );
  assert.match(turso.secrets["libsql-jwt-key.pem"].value, /BEGIN PUBLIC KEY/);
  const pg = await ask(ctx([["App database", "3"], NO_OWNER]).c);
  assert.match(
    pg.secrets.KET_APP_DB_URL.value,
    /^postgres:\/\/ket:[0-9a-f]{48}@ket-postgres:5432\/ket$/,
  );
  assert.equal(pg.secrets["postgres-password"].value.length, 48);
});

test("ask: expert mode records changed values only; credential vars go to the secrets volume", async () => {
  const { c, t } = ctx([
    ["Expert settings", "y"],
    ["Change node settings", "y"],
    ["KET_STOP_ON_ROLE_FAILURE", "false"],
    ["Change alerts", "y"],
    ["KET_SMTP_URL", "smtp://u:p@mail:587"],
    NO_OWNER,
  ]);
  const a = await ask(c);
  assert.deepEqual(a.env, { KET_STOP_ON_ROLE_FAILURE: "false" });
  assert.deepEqual(a.secrets.KET_SMTP_URL, { value: "smtp://u:p@mail:587", source: "pasted" });
  assert.equal(ketEnv(a).KET_STOP_ON_ROLE_FAILURE, "false");
  // settings ket-setup owns are never offered
  assert.ok(!t.output().includes("? KET_PUBLIC_URL"));
  assert.ok(!t.output().includes("? KET_SECRET_KEY_BASE"));
  assert.ok(!t.output().includes("smtp://u:p@mail"));
});

test("ask: the hidden [docs] table is never asked, --expert with every group opened included", async () => {
  const hidden = /\[docs\]|ket-docs|KET_DOCS_UPSTREAM|Docs site/;
  const plain = ctx([NO_OWNER]);
  const a = await ask(plain.c);
  assert.equal(a.docs, undefined);
  assert.doesNotMatch(plain.t.output(), hidden);
  const open: [string, string][] = Array.from({ length: 60 }, () => ["Change ", "y"]);
  const expert = ctx([...open, NO_OWNER], { expert: true });
  const e = await ask(expert.c);
  assert.match(
    expert.t.output(),
    /KET_MCP_PUBLIC_DOCS/,
    "the group of KET_DOCS_UPSTREAM was opened",
  );
  assert.doesNotMatch(expert.t.output(), hidden);
  assert.ok(!("KET_DOCS_UPSTREAM" in e.env));
  assert.doesNotMatch(summary(e).join("\n"), hidden);
});

test("ask: pasted secrets are validated", async () => {
  const { c, t } = ctx([
    ["Secret key base", "2"],
    ["Paste the secret key base", "too short"],
    ["Paste the secret key base", "x".repeat(64)],
    NO_OWNER,
  ]);
  const a = await ask(c);
  assert.deepEqual(a.secrets.KET_SECRET_KEY_BASE, { value: "x".repeat(64), source: "pasted" });
  assert.match(t.output(), /64 or more bytes/);
});

test("secrets: generated values pass the validators; the libSQL token verifies", () => {
  assert.equal(validKeyBase(genKeyBase()), null);
  assert.equal(validKeyring(genKeyring()), null);
  assert.equal(validKeyring("k1:short"), "kid:base64(32 bytes), comma separated (k1:…=)");
  const { publicPem, token } = genLibsqlAuth();
  const [h, b, s] = token.split(".");
  assert.ok(
    verify(null, Buffer.from(`${h}.${b}`), createPublicKey(publicPem), Buffer.from(s, "base64url")),
  );
  assert.deepEqual(JSON.parse(Buffer.from(b, "base64url").toString()).a, "rw");
  assert.equal(halfMemory(0), "4g");
  assert.equal(halfMemory(3 * 1024 ** 3), "1g");
});

test("docker checks: versions, socket permissions, a stopped daemon", async () => {
  const ok = fakeDocker((args) =>
    args[0] === "version"
      ? { out: JSON.stringify({ Client: { Version: "29.1.0" }, Server: { Version: "29.1.0" } }) }
      : {
          out: JSON.stringify({
            OperatingSystem: "Ubuntu",
            Architecture: "x86_64",
            NCPU: 8,
            MemTotal: 8e9,
          }),
        },
  );
  const info = await checkDocker(ok.docker);
  assert.deepEqual([info.server, info.cpus, info.memBytes], ["29.1.0", 8, 8e9]);
  const old = fakeDocker(() => ({
    out: JSON.stringify({ Client: { Version: "23.0" }, Server: { Version: "23.0.1" } }),
  }));
  await assert.rejects(checkDocker(old.docker), /too old/);
  const perm = fakeDocker(() => ({
    code: 1,
    err: "permission denied while trying to connect to the Docker daemon socket",
  }));
  await assert.rejects(checkDocker(perm.docker), (e: unknown) => {
    return e instanceof SetupError && /docker group/.test(e.fix);
  });
  const down = fakeDocker(() => ({
    code: 1,
    out: JSON.stringify({ Client: { Version: "29.1.0" }, Server: null }),
  }));
  await assert.rejects(checkDocker(down.docker), /does not answer/);
  const missing = fakeDocker(() => ({ code: 127 }));
  await assert.rejects(checkDocker(missing.docker), /not installed/);
});

test("ghcr auth: a private image asks for a token and logs in over stdin, once", async () => {
  let loggedIn = false;
  const f = fakeDocker((args, opts) => {
    if (args[0] === "manifest")
      return loggedIn ? {} : { code: 1, err: "unauthorized: authentication required" };
    if (args[0] === "image") return { code: 1 };
    if (args[0] === "login") {
      assert.equal(opts?.input, "ghp_tok\n");
      loggedIn = true;
    }
    return {};
  });
  const t = memTerm(["octo", "ghp_tok"]);
  await checkImage(f.docker, makeUi(t), "ghcr.io/o/ket:1");
  assert.deepEqual(
    f.calls.map((c) => c.args[0]),
    ["manifest", "image", "login", "manifest"],
  );
  assert.ok(f.calls.every((c) => !c.args.includes("ghp_tok")));
  assert.ok(!t.output().includes("ghp_tok"));
  const missing = fakeDocker(() => ({ code: 1, err: "manifest unknown" }));
  await assert.rejects(checkImage(missing.docker, makeUi(memTerm([])), "x:1"), /cannot read x:1/);
});

test("preflight refuses an existing install; apply runs steps and waits for health and readiness", async () => {
  const a = answers("clickhouse", true, "sqlite", false);
  const steps = planInstall(a, "1");
  const taken = fakeDocker((args) =>
    args[0] === "volume" && args[2] === "ket-secrets" ? {} : args[0] === "ps" ? {} : { code: 1 },
  );
  await assert.rejects(preflight(taken.docker, a, steps), /volume ket-secrets/);
  const free = fakeDocker(() => ({ code: 1 }));
  await preflight(free.docker, a, steps);

  let polls = 0;
  const run = fakeDocker((args) => {
    if (args[0] === "inspect")
      return { out: ++polls < 3 ? "running 0 starting\n" : "running 0 healthy\n" };
    return {};
  });
  await apply(run.docker, makeUi(memTerm([])), steps, {
    image: a.image,
    setupVersion: "1",
    dryRun: false,
    yes: true,
    expert: false,
    pollMs: 0,
  });
  // ClickHouse: two starting polls then healthy; Ket: healthy at once
  assert.equal(polls, 4);
  const inputs = run.calls.filter((c) => c.opts?.input !== undefined).length;
  assert.equal(inputs, 3);
  const bad = fakeDocker((args) => (args[0] === "inspect" ? { out: "running 0 unhealthy" } : {}));
  await assert.rejects(
    apply(bad.docker, makeUi(memTerm([])), steps, {
      image: "",
      setupVersion: "1",
      dryRun: false,
      yes: true,
      expert: false,
      pollMs: 0,
    }),
    /unhealthy/,
  );
});

test("install --dry-run --yes prints the plan and touches nothing", async () => {
  const f = fakeDocker(() => ({}));
  const t = memTerm([]);
  const code = await install(f.docker, makeUi(t), {
    image: "ghcr.io/o/ket:1",
    setupVersion: "1",
    dryRun: true,
    yes: true,
    expert: false,
  });
  assert.equal(code, 0);
  assert.equal(f.calls.length, 0);
  const out = t.output();
  assert.match(out, /docker network create --driver bridge/);
  assert.match(out, /# stdin: secret, not shown/);
  assert.match(out, /docker run -d --name ket-clickhouse/);
});

test("install creates the owner account through docker exec with the password on stdin", async () => {
  const f = fakeDocker((args) => {
    if (args[0] === "version")
      return { out: JSON.stringify({ Client: { Version: "29" }, Server: { Version: "29" } }) };
    if (args[0] === "info") return { out: "{}" };
    if (["network", "volume", "container"].includes(args[0]) && ["inspect"].includes(args[1]))
      return { code: 1 };
    if (args[0] === "inspect") return { out: "running 0 healthy" };
    return {};
  });
  const lines = [
    "",
    "2",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "n",
    "y",
    "me@example.com",
    "a-long-password!",
    "y",
    "n",
  ];
  const t = memTerm(lines);
  const code = await install(f.docker, makeUi(t), {
    image: "img:1",
    setupVersion: "1",
    dryRun: false,
    yes: false,
    expert: false,
    pollMs: 0,
  });
  assert.equal(code, 0);
  const exec = f.calls.find((c) => c.args[0] === "exec");
  assert.deepEqual(exec?.args, [
    "exec",
    "-i",
    "ket",
    "/opt/ket/bin/ket-entry",
    "admin",
    "create",
    "me@example.com",
    "--project",
    "app",
  ]);
  assert.equal(exec?.opts?.input, "a-long-password!\n");
  assert.ok(!t.output().includes("a-long-password!"));
  assert.ok(f.calls.every((c) => !c.args.join(" ").includes("a-long-password!")));
});

test("args: flags, --version alone vs with a tag, bad names", async () => {
  assert.equal((parseArgs(["--version"]) as { command: string }).command, "version");
  const a = parseArgs(["--version", "1.2.3", "--name", "prod", "--dry-run", "--expert"]);
  assert.ok(
    typeof a !== "string" && a.tag === "1.2.3" && a.name === "prod" && a.dryRun && a.expert,
  );
  assert.match(parseArgs(["--name", "Bad Name"]) as string, /--name/);
  assert.match(parseArgs(["--frobnicate"]) as string, /unknown flag/);
  const t = memTerm([]);
  assert.equal(await run(["--bill"], makeUi(t), {}), 2);
  assert.equal(await run(["--help"], makeUi(memTerm([])), {}), 0);
});

test("the expert catalog is generated from deploy/compose/.env.example", () => {
  const example = readFileSync(join(here, "../../../deploy/compose/.env.example"), "utf8");
  const catalog = readFileSync(join(here, "../src/env-catalog.ts"), "utf8");
  assert.equal(catalog, render(example), "run node scripts/gen-env.ts");
});

test("apply fails fast on a crash-looping container and prints how to remove the partial install", async () => {
  const a = answers("clickhouse", true, "sqlite", false);
  const steps = planInstall(a, "1");
  let inspects = 0;
  const f = fakeDocker((args) => {
    if (args[0] === "inspect")
      return { out: ++inspects < 2 ? "restarting 1 starting" : "restarting 2 starting" };
    if (args[0] === "logs") return { err: "boom: bad keyring" };
    return {};
  });
  const t = memTerm([]);
  await assert.rejects(
    apply(f.docker, makeUi(t), steps, {
      image: "",
      setupVersion: "1",
      dryRun: false,
      yes: true,
      expert: false,
      pollMs: 0,
    }),
    /ket-clickhouse keeps exiting \(restarting, 2 restarts\).*\n.*boom: bad keyring/s,
  );
  assert.equal(inspects, 2);
  const out = t.output();
  assert.match(out, /docker rm -f ket-clickhouse/);
  assert.match(out, /docker volume rm ket-secrets/);
  assert.match(out, /docker network rm ket\n/);
  assert.ok(!out.includes("docker rm -f ket\n"), "Ket was never started");
  // a failed docker run: its container is listed first
  const failing = fakeDocker((args) =>
    args[0] === "run" && args[1] === "-d" ? { code: 125, err: "port is already allocated" } : {},
  );
  const t2 = memTerm([]);
  await assert.rejects(
    apply(failing.docker, makeUi(t2), steps, {
      image: "",
      setupVersion: "1",
      dryRun: false,
      yes: true,
      expert: false,
      pollMs: 0,
    }),
    /port is already allocated/,
  );
  assert.match(t2.output(), /Nothing was rolled back[^\n]*\n {2}docker rm -f ket-clickhouse\n/);
  assert.deepEqual(cleanupCommands([]), []);
});

test("errors of a step with stdin never show the secret", () => {
  const sql =
    "SET PASSWORD FOR 'root' = PASSWORD('s3cr3tdoris');\nCREATE DATABASE IF NOT EXISTS ket;\n";
  const err =
    "ERROR 1064 (42000): near 'SET PASSWORD FOR 'root' = PASSWORD('s3cr3tdoris')' at line 1\nmore";
  const r = redacted(err, sql);
  assert.ok(!r.includes("s3cr3tdoris"), r);
  assert.match(r, /^ERROR 1064/);
  assert.ok(!r.includes("more"));
  assert.equal(redacted("plain\nsecond", undefined), "plain");
});

test("validators: URL without query, bind path without commas, upper-case volume names", () => {
  assert.equal(validHttpUrl("http://ch:8123"), null);
  assert.equal(validHttpUrl("http://ch:8123/base"), null);
  assert.notEqual(validHttpUrl("http://ch:8123/?x=1"), null);
  assert.notEqual(validHttpUrl("http://ch:8123/#a"), null);
  assert.equal(validAbsPath("/srv/ket"), null);
  assert.notEqual(validAbsPath("/data,readonly=false"), null);
  assert.equal(validVolume("MyData_1.v"), null);
  assert.notEqual(validVolume("-bad"), null);
});

test("tui: a piped password is read hidden and keeps its spaces", async () => {
  const t = memTerm(["  pass word  ", "  name  "]);
  const ui = makeUi(t);
  assert.equal(await ui.password("pw"), "  pass word  ");
  assert.equal(await ui.text("name"), "name");
  assert.equal(t.hidden(), 1);
  assert.ok(!t.output().includes("pass word"));
});

test("bill: every combination round-trips through bill.toml without a secret value", () => {
  for (const [k, m, app, am] of combos) {
    const a = answers(k, m, app, am);
    a.env = { KET_LOG_LEVEL: "debug" };
    a.secrets.KET_SMTP_URL = { value: "smtp://u:s3cr3tsmtp@mail", source: "pasted" };
    const text = toBill(a, "1.0.0", "2026-11-25");
    assert.ok(!text.includes("s3cr3t"), `${k}/${m}/${app}/${am}: secret in the bill`);
    const b = fromBill(text);
    const strip = (x: Answers) => ({
      ...x,
      secrets: Object.fromEntries(Object.entries(x.secrets).map(([f, s]) => [f, s.source])),
    });
    assert.deepEqual(strip(b), strip(a), `${k}/${m}/${app}/${am}`);
    // the same answers plan the same containers (spec labels included)
    assert.deepEqual(
      planInstall({ ...b, secrets: a.secrets }, "2").map((s) => s.kind === "docker" && s.args),
      planInstall(a, "2").map((s) => s.kind === "docker" && s.args),
    );
  }
  const c = answers("clickhouse", true, "sqlite", false);
  c.storage = { kind: "bind", source: "/srv/ket" };
  assert.deepEqual(fromBill(toBill(c, "1", "d")).storage, c.storage);
});

test("tui: a hidden line typed key by key on a TTY stdin under a piped stdout keeps every key", async () => {
  const stdin = new PassThrough() as PassThrough & {
    isTTY: boolean;
    setRawMode: (on: boolean) => void;
  };
  const raw: boolean[] = [];
  stdin.isTTY = true;
  stdin.setRawMode = (on) => {
    raw.push(on);
  };
  let out = "";
  const t = nodeTerm(stdin as unknown as typeof process.stdin, {
    isTTY: false,
    write: (s: string | Uint8Array) => {
      out += String(s);
      return true;
    },
  });
  const line = t.line(true);
  for (const k of ["a", "b", "x", "\u007f", "c", "\r"]) stdin.write(k);
  assert.equal(await line, "abc");
  assert.deepEqual(raw, [true, false]);
  stdin.write("next\n");
  assert.equal(await t.line(), "next");
  assert.equal(out, "");
  stdin.destroy();
});

test("a failed Docker step names its own fix", () => {
  assert.match(
    stepFix("Bind for 0.0.0.0:80 failed: port is already allocated"),
    /another program uses the port/,
  );
  assert.match(stepFix("write /x: no space left on device"), /free disk space/);
  assert.match(stepFix("anything else"), /run ket-setup again/);
});
