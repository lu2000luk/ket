// The ket commands against a fake Ket server (the REST routes of the Ops they call, 03 §15.1).
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, beforeEach, describe, test } from "node:test";
import { Api } from "../src/api.ts";
import { main, parseArgs } from "../src/cli.ts";
import { credentialsPath } from "../src/config.ts";
import { ApiError, CliError, errorText, networkError } from "../src/errors.ts";
import { findScripts, localScripts } from "../src/scripts.ts";
import { fakeKet, problem } from "./fake-server.ts";

const tmp = mkdtempSync(join(tmpdir(), "ket-cli-"));
process.env.XDG_CONFIG_HOME = join(tmp, "config");
after(() => rmSync(tmp, { recursive: true, force: true }));

async function ket(args: string[], cwd: string, extra: Partial<Parameters<typeof main>[1]> = {}) {
  let out = "";
  let err = "";
  const code = await main(args, { out: (s) => (out += s), err: (s) => (err += s), cwd, ...extra });
  return { code, out, err };
}

function project(url: string, name: string) {
  const dir = join(tmp, name);
  mkdirSync(join(dir, "scripts"), { recursive: true });
  writeFileSync(
    join(dir, "ket.config.json"),
    JSON.stringify({
      url,
      project: "prj_1",
      environments: { dev: "env_dev", production: "env_prod" },
      defaultEnv: "dev",
    }),
  );
  writeFileSync(
    join(dir, "scripts", "welcome.ts"),
    `capabilities({ kv: "write" });\nevents.event("signup").trigger = async () => {};\n`,
  );
  mkdirSync(join(dir, "scripts", "multi"), { recursive: true });
  writeFileSync(
    join(dir, "scripts", "multi", "index.ts"),
    `import { x } from "./lib.ts";\ncrash.report = async () => { void x; };\n`,
  );
  writeFileSync(join(dir, "scripts", "multi", "lib.ts"), "export const x = 1;\n");
  writeFileSync(join(dir, "scripts", "multi", "index.test.ts"), "// not uploaded\n");
  return dir;
}

test("a failure prints what happened, why and the fix", async () => {
  const refused = Object.assign(new TypeError("fetch failed"), {
    cause: { code: "ECONNREFUSED", message: "connect ECONNREFUSED 127.0.0.1:8080" },
  });
  const text = errorText(networkError("http://127.0.0.1:8080", refused));
  assert.match(text, /the Ket server at http:\/\/127\.0\.0\.1:8080 cannot be reached/);
  assert.match(text, /Why: nothing listens at this address/);
  assert.match(text, /Fix: .*docker compose/);
  assert.match(errorText(new CliError("no script", "name one")), /Fix: name one/);

  const api = new ApiError(403, "forbidden", "no", { request_id: "req_1" }, "why", {
    text: "ask",
    page: { path: "/admin/health", label: "Health" },
  });
  const lines = errorText(api, "https://k");
  for (const s of ["Why: why", "Fix: ask", "Open: https://k/admin/health", "Request: req_1"])
    assert.ok(lines.includes(s), lines);

  const dir = join(tmp, "broken");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "ket.config.json"), "{");
  const r = await ket(["scripts", "deploy", "x"], dir);
  assert.equal(r.code, 1);
  assert.match(r.err, /ket\.config\.json cannot be loaded[\s\S]*Fix: correct the JSON/);
});

test("argv parsing", () => {
  assert.deepEqual(parseArgs(["scripts", "deploy", "a", "--env", "dev", "--wait", "--canary=5"]), {
    _: ["scripts", "deploy", "a"],
    flags: { env: "dev", wait: true, canary: "5" },
  });
});

test("Api.request: path params from the input, the rest as query (GET) or JSON body", () => {
  const api = new Api({ url: "http://k/" });
  assert.deepEqual(
    api.request("script_logs.query", { env_id: "env 1", script_id: "scr_1", limit: 5 }),
    {
      method: "GET",
      url: "http://k/api/v1/environments/env%201/scripts/logs?script_id=scr_1&limit=5",
    },
  );
  assert.deepEqual(
    api.request("scripts.deploy", { env_id: "e", script_id: "s", version_id: "v" }),
    {
      method: "POST",
      url: "http://k/api/v1/environments/e/scripts/s/deploy",
      body: '{"version_id":"v"}',
    },
  );
  assert.throws(() => api.request("scripts.deploy", { env_id: "e" }), /script_id is required/);
});

describe("against a fake server", () => {
  let srv: Awaited<ReturnType<typeof fakeKet>>;
  const created: string[] = [];
  let deployments: { id: string; status: string }[] = [];

  before(async () => {
    process.env.KET_TOKEN = "ket_sat_test";
    srv = await fakeKet({
      "GET /api/v1/projects/:project_id/script-types": (r) => ({
        body: {
          api_version: "2026-11",
          env_d_ts: `// env ${r.query.env_id}\n`,
          counts: { events: 2 },
        },
      }),
      "GET /api/v1/projects/:project_id/scripts/runtime": () => ({
        body: { workerd_version: "1.0.0", compat_date: "2026-11-01", api_versions: ["2026-11"] },
      }),
      "GET /api/v1/projects/:project_id/scripts/:id": (_r, p) =>
        created.includes(p.id)
          ? { body: { id: `scr_${p.id}`, slug: p.id } }
          : problem(404, "not_found", "script not found"),
      "POST /api/v1/projects/:project_id/scripts": (r) => {
        created.push(String(r.body.slug));
        return { body: { id: `scr_${r.body.slug}`, slug: r.body.slug } };
      },
      "POST /api/v1/projects/:project_id/scripts/:script_id/versions": (_r, p) => ({
        status: 202,
        body: { id: `scv_${p.script_id}`, number: 1, status: "building" },
      }),
      "GET /api/v1/projects/:project_id/script_versions/:id": (_r, p) => ({
        body: {
          id: p.id,
          number: 1,
          status: p.id === "scv_broken" ? "failed" : "ready",
          deps: { "lodash-es": { version: "4.17.21" } },
          diagnostics: [{ severity: "warning", message: "unused x", file: "index.ts", line: 2 }],
        },
      }),
      "GET /api/v1/projects/:project_id/scripts/:script_id/versions": () => ({
        body: { versions: [{ id: "scv_latest", number: 7, status: "ready" }] },
      }),
      "POST /api/v1/environments/:env_id/scripts/:script_id/deploy": (r) => {
        const d = {
          id: `dpl_${deployments.length + 1}`,
          status: "active",
          track: (r.body.track as string) ?? "stable",
          rollout_bp: (r.body.rollout_bp as number) ?? 10000,
        };
        deployments.push(d);
        return { body: d };
      },
      "GET /api/v1/environments/:env_id/scripts/deployments": () => ({ body: { deployments } }),
      "POST /api/v1/environments/:env_id/scripts/:script_id/rollback": (r) => ({
        body: { id: "dpl_rb", version_id: r.body.to_version_id ?? "scv_prev" },
      }),
      "GET /api/v1/environments/:env_id/scripts/logs": () => ({
        body: {
          logs: [
            { ts: "t2", level: "info", inv_id: "inv_2", message: "second" },
            { ts: "t1", level: "warn", inv_id: null, message: "first" },
          ],
        },
      }),
      "GET /api/v1/environments/:env_id/scripts/invocations": (r) => ({
        body: {
          invocations: [
            {
              ts: "t",
              inv_id: "inv_9",
              hook: "crash.report",
              status: r.query.status,
              error: { name: "TypeError" },
            },
          ],
        },
      }),
      "GET /api/v1/environments/:env_id/events/tail": () => ({
        sse: [
          "retry: 2000\n\n",
          `event: rows\ndata: ${JSON.stringify({
            rows: [
              {
                ts: "t3",
                level: "error",
                inv_id: "inv_3",
                message: "live",
                script_id: "scr_welcome",
              },
              { ts: "t4", level: "info", message: "other", script_id: "scr_other" },
            ],
          })}\n\n`,
        ],
      }),
      "POST /api/v1/environments/:env_id/scripts/test": (r) => ({
        body: { status: "ok", from: r.body.from, result: null, effects: [] },
      }),
      "GET /api/v1/environments/:env_id/scripts/dead_letters": () => ({
        body: { dead_letters: [{ id: 42, hook: "webhooks.receive:stripe", attempts: 5 }] },
      }),
      "POST /api/v1/environments/:env_id/scripts/dead_letters/:id/retry": () => ({
        body: { id: 42 },
      }),
      "POST /api/v1/projects/:project_id/annotations": (r) => ({
        status: 201,
        body: { id: "ann_1", starts_at: r.body.starts_at ?? "2026-12-01T10:00:00.000Z", ...r.body },
      }),
      "GET /api/v1/projects/:project_id/annotations": () => ({
        body: {
          annotations: [
            { id: "ann_1", starts_at: "t1", kind: "api", tags: ["ci", "v2"], text: "Deployed" },
          ],
        },
      }),
      "GET /.well-known/oauth-authorization-server": () => ({ status: 404, body: {} }),
    });
  });
  after(async () => {
    delete process.env.KET_TOKEN;
    await srv.close();
  });
  beforeEach(() => {
    srv.reqs.length = 0;
  });

  test("ket types writes .ket/env.d.ts for the default env", async () => {
    const dir = project(srv.url, "types");
    const r = await ket(["types"], dir);
    assert.equal(r.code, 0, r.err);
    assert.equal(readFileSync(join(dir, ".ket", "env.d.ts"), "utf8"), "// env env_dev\n");
    assert.match(r.out, /events 2/);
    assert.equal(srv.reqs[0].headers.authorization, "Bearer ket_sat_test");
    // the same types leave the file alone (ket dev re-runs this on a timer and prints only changes)
    const again = await ket(["types"], dir);
    assert.match(again.out, /env\.d\.ts unchanged/);
  });

  test("ket scripts push creates the script, uploads sources (not tests) and waits for the build", async () => {
    const dir = project(srv.url, "push");
    mkdirSync(join(dir, ".ket"), { recursive: true });
    writeFileSync(
      join(dir, ".ket", "deps.lock.json"),
      JSON.stringify({ "lodash-es": { version: "4.17.21" } }),
    );
    const r = await ket(["scripts", "push", "--message", "first"], dir);
    assert.equal(r.code, 0, r.err);
    assert.match(r.out, /multi: scv_multi \(#1\) ready/);
    assert.match(r.out, /lodash-es@4\.17\.21/);
    assert.match(r.out, /warning: index\.ts:2: unused x/);
    const uploads = srv.reqs.filter((q) => q.method === "POST" && q.path.endsWith("/versions"));
    const multi = uploads.find((q) => q.path.includes("/multi/"));
    assert.deepEqual(Object.keys(multi?.body.files as object).sort(), ["index.ts", "lib.ts"]);
    assert.equal(multi?.body.entry, "index.ts");
    assert.equal(multi?.body.message, "first");
    assert.deepEqual(multi?.body.lock, { "lodash-es": { version: "4.17.21" } });
    const single = uploads.find((q) => q.path.includes("/welcome/"));
    assert.deepEqual(Object.keys(single?.body.files as object), ["index.ts"]);
  });

  test("ket scripts deploy: pushes the working copy, deploys it, --wait until active", async () => {
    const dir = project(srv.url, "deploy");
    deployments = [];
    const bad = await ket(
      ["scripts", "deploy", "welcome", "--env", "production", "--wait", "--wait-timeout", "0"],
      dir,
    );
    assert.equal(bad.code, 1);
    assert.match(bad.err, /--wait-timeout takes seconds/);
    const r = await ket(["scripts", "deploy", "welcome", "--env", "production", "--wait"], dir);
    assert.equal(r.code, 0, r.err);
    const dep = srv.reqs.find((q) => q.path.endsWith("/deploy"));
    assert.equal(dep?.path, "/api/v1/environments/env_prod/scripts/welcome/deploy");
    assert.equal(dep?.body.version_id, "scv_welcome");
    assert.match(r.out, /dpl_1 is healthy/);
  });

  test("a script another tool runs is pushed as its one file, with no code settings", async () => {
    const dir = project(srv.url, "external");
    mkdirSync(join(dir, "scripts", "orders"), { recursive: true });
    const file = '{"hooks":[{"id":"crash.report.background"}],"external":{"integration":"n8n"}}';
    writeFileSync(join(dir, "scripts", "orders", "ket.external.json"), file);
    writeFileSync(join(dir, "scripts", "orders", "README.md"), "not sent");
    const r = await ket(["scripts", "push", "orders"], dir);
    assert.equal(r.code, 0, r.err);
    const create = srv.reqs.find((q) => q.method === "POST" && q.body.slug === "orders");
    assert.equal(create?.body.runtime, "external");
    const push = srv.reqs.find((q) => q.method === "POST" && q.path.includes("/orders/versions"));
    assert.deepEqual(push?.body, { files: { "ket.external.json": file } });
    assert.deepEqual(
      localScripts(join(dir, "scripts")).map((s) => s.slug),
      findScripts(join(dir, "scripts"))
        .map((s) => s.slug)
        .filter((s) => s !== "orders"),
    );
  });

  test("ket scripts deploy --version latest --canary 5", async () => {
    const dir = project(srv.url, "canary");
    const r = await ket(
      ["scripts", "deploy", "welcome", "--env", "dev", "--version", "latest", "--canary", "5"],
      dir,
    );
    assert.equal(r.code, 0, r.err);
    const dep = srv.reqs.find((q) => q.path.endsWith("/deploy"));
    assert.deepEqual(dep?.body, { version_id: "scv_latest", track: "canary", rollout_bp: 500 });
    assert.match(r.out, /canary 5 %/);
  });

  test("rollback, logs, logs --status, logs --follow, replay, dead letters", async () => {
    const dir = project(srv.url, "ops");
    created.push("welcome");
    let r = await ket(["scripts", "rollback", "welcome", "--env", "dev", "--to", "scv_old"], dir);
    assert.match(r.out, /rolled back to scv_old/);

    r = await ket(["scripts", "logs", "welcome", "--env", "dev"], dir);
    assert.equal(r.code, 0, r.err);
    assert.ok(r.out.indexOf("first") < r.out.indexOf("second"), "oldest first");
    assert.equal(srv.reqs.at(-1)?.query.script_id, "scr_welcome");

    r = await ket(["scripts", "logs", "welcome", "--env", "dev", "--status", "error"], dir);
    assert.match(r.out, /inv_9 crash\.report error/);

    r = await ket(["scripts", "logs", "welcome", "--env", "dev", "--follow"], dir);
    assert.equal(r.code, 0, r.err);
    assert.match(r.out, /live/);
    assert.doesNotMatch(r.out, /other/);
    assert.equal(srv.reqs.at(-1)?.query.stream, "scripts");

    r = await ket(["scripts", "replay", "inv_123", "--env", "dev"], dir);
    assert.equal(r.code, 0, r.err);
    assert.deepEqual(srv.reqs.at(-1)?.body, { from: { inv_id: "inv_123" } });

    r = await ket(["scripts", "dead-letters", "--env", "dev"], dir);
    assert.match(r.out, /42\twebhooks\.receive:stripe\tattempts 5/);
    r = await ket(["scripts", "dead-letters", "--env", "dev", "--retry", "42"], dir);
    assert.equal(
      srv.reqs.at(-1)?.path,
      "/api/v1/environments/env_dev/scripts/dead_letters/42/retry",
    );
  });

  test("ket annotate and ket annotations list (22 §20)", async () => {
    const dir = project(srv.url, "annotate");
    let r = await ket(
      [
        "annotate",
        "Deployed v2",
        "--at",
        "1795168800",
        "--env",
        "production",
        "--tag",
        "ci",
        "--tag=v2",
      ],
      dir,
    );
    assert.equal(r.code, 0, r.err);
    const post = srv.reqs.at(-1);
    assert.equal(post?.path, "/api/v1/projects/prj_1/annotations");
    assert.deepEqual(post?.body, {
      text: "Deployed v2",
      starts_at: "2026-11-20T10:00:00.000Z",
      env_id: "production",
      tags: ["ci", "v2"],
    });
    assert.match(r.out, /^ann_1\t/);

    r = await ket(["annotate", "Every env", "--env", "all"], dir);
    assert.equal(srv.reqs.at(-1)?.body.env_id, null);

    r = await ket(["annotations", "list", "--tag", "a,b"], dir);
    assert.equal(r.code, 0, r.err);
    assert.equal(srv.reqs.at(-1)?.query.tags, '["a,b"]');
    assert.match(r.out, /ann_1\tt1\tapi\tci,v2\tDeployed/);

    r = await ket(["annotate"], dir);
    assert.equal(r.code, 1);
  });

  test("API errors and usage errors exit non-zero with a message", async () => {
    const dir = project(srv.url, "errors");
    let r = await ket(["scripts", "deploy", "welcome", "--env", "nope"], dir);
    assert.equal(r.code, 1);
    assert.match(r.err, /environment "nope" is not in ket.config/);
    r = await ket(["scripts", "nope"], dir);
    assert.equal(r.code, 2);
    r = await ket(["scripts", "replay", "inv_1"], join(tmp, "nowhere"));
    assert.equal(r.code, 1);
  });

  test("login stores a token per server (0600 file); logout forgets it", async () => {
    delete process.env.KET_TOKEN;
    const dir = project(srv.url, "login");
    let r = await ket(["login", "--token", "nope"], dir);
    assert.equal(r.code, 1);
    assert.match(r.err, /ket_pat_ or ket_sat_/);
    r = await ket(["login"], dir, { prompt: async () => "ket_pat_abc" });
    assert.equal(r.code, 0, r.err);
    const creds = JSON.parse(readFileSync(credentialsPath(), "utf8"));
    assert.equal(creds.hosts[srv.url].token, "ket_pat_abc");
    r = await ket(["types"], dir);
    assert.equal(srv.reqs.at(-1)?.headers.authorization, "Bearer ket_pat_abc");
    r = await ket(["logout"], dir);
    assert.match(r.out, /logged out/);
    r = await ket(["types"], dir);
    assert.equal(r.code, 1);
    assert.match(r.err, /not logged in/);
    process.env.KET_TOKEN = "ket_sat_test";
  });

  test("ket init scaffolds a project the other commands find", async () => {
    const dir = join(tmp, "init");
    mkdirSync(dir);
    let r = await ket(
      ["init", "--url", srv.url, "--project", "prj_9", "--env", "dev=env_d,production=env_p"],
      dir,
    );
    assert.equal(r.code, 0, r.err);
    for (const f of [
      "ket.config.ts",
      "scripts/welcome.ts",
      "scripts/welcome.test.ts",
      "tsconfig.json",
      "package.json",
      ".gitignore",
    ])
      assert.ok(existsSync(join(dir, "ket", f)), f);
    assert.equal(
      JSON.parse(readFileSync(join(dir, "ket", "tsconfig.json"), "utf8")).extends,
      "@ket/script-types/tsconfig",
    );
    r = await ket(["scripts", "list"], dir);
    assert.match(r.out, /^welcome\t/m);
    r = await ket(["types"], dir);
    assert.equal(r.code, 0, r.err);
    assert.equal(srv.reqs.at(-1)?.query.env_id, "env_d");
    r = await ket(["init"], dir);
    assert.equal(r.code, 1, "refuses to overwrite");
  });
});

test("login: OAuth device flow (RFC 8628) when the server offers it", async () => {
  let polls = 0;
  const srv = await fakeKet({
    "GET /.well-known/oauth-authorization-server": () => ({
      body: {
        device_authorization_endpoint: `${base()}/oauth/device`,
        token_endpoint: `${base()}/oauth/token`,
      },
    }),
    "POST /oauth/device": () => ({
      body: {
        device_code: "dc",
        user_code: "ABCD-EFGH",
        verification_uri: "https://k/device",
        interval: 0,
        expires_in: 60,
      },
    }),
    "POST /oauth/token": () =>
      ++polls < 2
        ? { status: 400, body: { error: "authorization_pending" } }
        : { body: { access_token: "ket_pat_device" } },
  });
  const base = () => srv.url;
  try {
    const dir = join(tmp, "device");
    mkdirSync(dir);
    writeFileSync(join(dir, "ket.config.json"), JSON.stringify({ url: srv.url }));
    const r = await ket(["login"], dir);
    assert.equal(r.code, 0, r.err);
    assert.match(r.out, /enter the code ABCD-EFGH/);
    assert.equal(
      JSON.parse(readFileSync(credentialsPath(), "utf8")).hosts[srv.url].token,
      "ket_pat_device",
    );
  } finally {
    await srv.close();
  }
});

test("ket scratch runs a file once, streams its events and resumes a dropped stream", async () => {
  process.env.KET_TOKEN = "ket_sat_test";
  const ev = (id: number, event: string, data: object) =>
    `id: ${id}\nevent: ${event}\ndata: ${JSON.stringify({ id, event, ts: 1, data })}\n\n`;
  let streams = 0;
  const srv = await fakeKet({
    "POST /api/v1/environments/:env_id/scratch_runs": () => ({
      body: { run_id: "inv_1", status: "running", read_only: true, capabilities: [] },
    }),
    "GET /api/v1/environments/:env_id/scratch_runs/:run_id/stream": (r) =>
      ++streams === 1
        ? { sse: ["retry: 2000\n\n", ev(1, "log", { level: "info", message: "hi" })] }
        : {
            sse: [
              ev(Number(r.query.after) + 1, "result", { value: { n: 42 } }),
              ev(Number(r.query.after) + 2, "done", { status: "ok", wall_ms: 3 }),
            ],
          },
    "POST /api/v1/environments/:env_id/scratch_runs/promote": (r) => ({
      body: { script: { id: `scr_${r.body.slug}` }, version: { id: "scv_1", status: "building" } },
    }),
  });
  try {
    const dir = project(srv.url, "scratch");
    writeFileSync(join(dir, "s.ts"), "console.log('hi');\nreturn { n: 42 };\n");
    const r = await ket(
      ["scratch", "s.ts", "--context", "user:usr_1", "--args", '{"a":1}', "--timeout", "500"],
      dir,
    );
    assert.equal(r.code, 0, r.err);
    assert.match(r.out, /info {2}hi/);
    assert.match(r.out, /"n": 42/);
    assert.match(r.err, /inv_1 \(read-only\)/);
    const run = srv.reqs.find((q) => q.method === "POST");
    assert.equal(run?.path, "/api/v1/environments/env_dev/scratch_runs");
    assert.deepEqual(run?.body, {
      source: "console.log('hi');\nreturn { n: 42 };\n",
      lang: "ts",
      allow_writes: false,
      context: { kind: "user", id: "usr_1" },
      args: { a: 1 },
      timeout_ms: 500,
    });
    const gets = srv.reqs.filter((q) => q.method === "GET");
    assert.deepEqual(
      gets.map((q) => [q.query.after, q.headers.accept]),
      [
        ["0", "text/event-stream"],
        ["1", "text/event-stream"],
      ],
    );
    const saved = await ket(["scratch", "s.ts", "--save", "nightly"], dir);
    assert.equal(saved.code, 0, saved.err);
    assert.match(saved.out, /saved as scr_nightly version scv_1 \(building\)/);
  } finally {
    delete process.env.KET_TOKEN;
    await srv.close();
  }
});
