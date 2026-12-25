// `ket` commands (03 §15.1). `main(argv, io)` is the whole CLI; bin.ts only wires process streams to it.
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { basename, dirname, join, relative, resolve } from "node:path";
import { createInterface } from "node:readline/promises";
import { setTimeout as sleep } from "node:timers/promises";
import { Api, ApiError } from "./api.ts";
import {
  envId,
  forgetToken,
  loadProject,
  type Project,
  readToken,
  saveToken,
  serverUrl,
} from "./config.ts";
import { type DevOptions, seedWorld, startDev } from "./dev.ts";
import { CliError, errorText, networkError } from "./errors.ts";
import { type Lock, resolveDeps } from "./local/deps.ts";
import { LocalRuntime } from "./local/runtime.ts";
import { workerdVersion } from "./local/workerd.ts";
import { runMcpBridge } from "./mcp.ts";
import {
  findScripts,
  findTests,
  localScripts,
  type ScriptSource,
  scriptForTest,
} from "./scripts.ts";
import { bundle, debugFileType, inject, uploadArtifact } from "./sourcemaps.ts";

type Obj = Record<string, unknown>;

export interface Io {
  out(s: string): void;
  err(s: string): void;
  cwd: string;
  fetch?: typeof fetch;
  /** reads one line (login prompts); default stdin */
  prompt?(q: string): Promise<string>;
  /** `ket dev` keeps running until this resolves (tests); default: until SIGINT */
  until?: Promise<unknown>;
}

export const VERSION = "0.1.0";

// ───────── argv ─────────
export interface Args {
  _: string[];
  flags: Record<string, string | boolean>;
}
const BOOL = new Set([
  "wait",
  "follow",
  "local",
  "remote",
  "inspect",
  "shadow",
  "update-deps",
  "json",
  "no-browser",
  "force",
  "help",
  "write",
  "confirm",
  "inject",
  "read-only",
]);
export function parseArgs(argv: string[]): Args {
  const a: Args = { _: [], flags: {} };
  for (let i = 0; i < argv.length; i++) {
    const t = argv[i];
    if (t === "--") {
      a._.push(...argv.slice(i + 1));
      break;
    }
    if (t.startsWith("--")) {
      const [k, v] = t.slice(2).split(/=(.*)/s, 2);
      if (v !== undefined) a.flags[k] = v;
      else if (BOOL.has(k) || argv[i + 1] === undefined || argv[i + 1].startsWith("--"))
        a.flags[k] = true;
      else a.flags[k] = argv[++i];
    } else if (t === "-h") a.flags.help = true;
    else a._.push(t);
  }
  return a;
}
/** `--wait-timeout <seconds>` (1 to 86400), else the command's default. */
function waitSeconds(a: Args, fallback: number): number {
  const raw = a.flags["wait-timeout"];
  if (raw === undefined) return fallback;
  const n = Number(raw);
  if (raw === true || !Number.isInteger(n) || n < 1 || n > 86_400)
    throw new CliError(
      "--wait-timeout takes seconds, 1 to 86400",
      "for example --wait-timeout 1800",
    );
  return n;
}
const str = (a: Args, k: string) =>
  typeof a.flags[k] === "string" ? (a.flags[k] as string) : undefined;

export const HELP = `ket ${VERSION} — Ket scripts from your terminal (docs/plan 03 §15)

  ket login [--url <server>] [--token <ket_pat_…>]   OAuth device flow (or paste a token); stored per server
  ket logout [--url <server>]
  ket init [--url <server>] [--project <prj_…>] [--env <slug>=<env_…>,…]
  ket types [--env <slug>]                          write .ket/env.d.ts (Op script_types.generate)
  ket dev [--local|--remote] [--env <slug>] [--port <n>] [--inspect] [--shadow]
                                                    [--types-interval <s>] (default 30, 0 = off)
  ket scripts list
  ket scripts test [pattern]                        run *.test.ts in local workerd (@ket/script-test)
  ket scripts push [script...] [--message <m>] [--update-deps] [--wait]
  ket scripts deploy <script> --env <slug> [--version <scv_…|latest>] [--canary <pct>] [--wait] [--message <m>]
  ket scripts rollback <script> --env <slug> [--to <scv_…>]
  ket scripts logs <script> --env <slug> [--follow] [--status error] [--limit <n>]
  ket scripts replay <inv_…|evt_…> --env <slug> [--local]
  ket scripts dead-letters --env <slug> [--retry <job_id>]
  ket scratch <file> [--env <slug>] [--write [--confirm]] [--context <kind>:<id>] [--args <json>]
                     [--timeout <ms>] [--json] [--save <slug>]
                                                    run a file once as you, live logs (03 §22); read-only
                                                    unless --write (--confirm in production); --save makes
                                                    it a script draft instead

  --wait stops after --wait-timeout <seconds>: 60 for a deployment, 600 for an upload.

  ket sourcemaps inject <dir>                       write //# debugId=<id> into built JS files and "debugId" into
                                                    their source maps (06 §2.5.4)
  ket sourcemaps upload <dir> [--release <r>] [--dist <d>] [--url-prefix <~/assets>] [--inject] [--wait]
                                                    upload the JS files with maps as one artifact bundle
  ket mcp [--url <server>] [--toolsets core|all|a,b] [--read-only] [--profile docs]
                                                    a stdio MCP server for stdio-only clients, bridged to
                                                    <server>/mcp with your token (07 §4)
  ket annotate "<text>" [--at <time>] [--end <time>] [--env <slug|env_…|all>] [--tag <t>]… [--link <url>]
                                                    a chart annotation, e.g. a deploy marker from CI (22 §20)
  ket annotations list [--from <time>] [--to <time>] [--env <slug>] [--tag <t>]… [--json]
  ket debug-files upload <file> [--type dsym|macho|elf|pe|pdb|breakpad|wasm|proguard] [--release <r>] [--wait]
                                                    upload a native debug file or a ProGuard/R8 mapping

  Server and token: --url, KET_URL or url in ket.config; KET_TOKEN (a ket_sat_ key in CI) or ket login.
`;

// ───────── main ─────────
export async function main(argv: string[], io: Io): Promise<number> {
  const a = parseArgs(argv);
  const [cmd, sub] = a._;
  let server: string | undefined;
  try {
    if (cmd === "version" || (!cmd && a.flags.version)) {
      io.out(`ket ${VERSION} (workerd ${workerdVersion()})\n`);
      return 0;
    }
    if (!cmd || a.flags.help || cmd === "help") {
      io.out(HELP);
      return 0;
    }
    const p = await loadProject(io.cwd);
    server = str(a, "url") ?? process.env.KET_URL ?? p.config.url;
    switch (cmd) {
      case "login":
        return await login(p, a, io);
      case "logout": {
        const url = serverUrl(p, str(a, "url"));
        io.out(forgetToken(url) ? `logged out of ${url}\n` : `no token stored for ${url}\n`);
        return 0;
      }
      case "init":
        return init(io.cwd, a, io);
      case "types":
        return await types(p, a, io);
      case "dev":
        return await dev(p, a, io);
      case "scratch":
        return await scratch(p, a, io);
      case "mcp":
        return await mcp(p, a, io);
      case "scripts":
        switch (sub) {
          case "list":
            return listScripts(p, io);
          case "test":
            return await runTests(p, a._[2], io);
          case "push":
            return await push(p, a, io);
          case "deploy":
            return await deploy(p, a, io);
          case "rollback":
            return await rollback(p, a, io);
          case "logs":
            return await logs(p, a, io);
          case "replay":
            return await replay(p, a, io);
          case "dead-letters":
            return await deadLetters(p, a, io);
        }
        io.err(`unknown command: ket scripts ${sub ?? ""}\n${HELP}`);
        return 2;
      case "sourcemaps":
        if (sub === "inject" || sub === "upload") return await sourcemaps(p, a, io, sub);
        io.err(`unknown command: ket sourcemaps ${sub ?? ""}\n${HELP}`);
        return 2;
      case "annotate":
        return await annotate(p, a, argv, io);
      case "annotations":
        if (sub === "list") return await listAnnotations(p, a, argv, io);
        io.err(`unknown command: ket annotations ${sub ?? ""}\n${HELP}`);
        return 2;
      case "debug-files":
        if (sub === "upload") return await debugFiles(p, a, io);
        io.err(`unknown command: ket debug-files ${sub ?? ""}\n${HELP}`);
        return 2;
    }
    io.err(`unknown command: ${cmd}\n${HELP}`);
    return 2;
  } catch (e) {
    io.err(errorText(e, server?.replace(/\/+$/, "")));
    return 1;
  }
}

const usage = (line: string) => new CliError("an argument is missing", `usage: ${line}`);

function api(p: Project, a: Args, io: Io): Api {
  const url = serverUrl(p, str(a, "url"));
  const token = readToken(url);
  if (!token)
    throw new CliError(
      `not logged in to ${url}`,
      "run ket login, or set KET_TOKEN to a ket_pat_ or ket_sat_ token",
    );
  return new Api({ url, token, fetch: io.fetch, userAgent: `ket-cli/${VERSION}` });
}

const project = (p: Project, a: Args) => {
  const id = str(a, "project") ?? p.config.project;
  if (!id)
    throw new CliError(
      "no project is chosen",
      "pass --project <prj_…>, or set project in ket.config.ts (ket init writes one)",
    );
  return id;
};

// ───────── mcp (07 §4): stdio ↔ <url>/mcp; stdout carries only JSON-RPC ─────────
async function mcp(p: Project, a: Args, io: Io): Promise<number> {
  const url = serverUrl(p, str(a, "url"));
  const token = readToken(url);
  const query: Record<string, string> = {};
  if (str(a, "toolsets")) query.toolsets = str(a, "toolsets") as string;
  if (a.flags["read-only"]) query.read_only = "1";
  if (str(a, "profile")) query.profile = str(a, "profile") as string;
  if (!token && query.profile !== "docs")
    throw new CliError(
      `not logged in to ${url}`,
      "run ket login, or set KET_TOKEN to a ket_pat_ or ket_sat_ token",
    );
  await runMcpBridge({
    url,
    token,
    query,
    fetch: io.fetch,
    err: io.err,
    userAgent: `ket-cli/${VERSION} mcp`,
  });
  return 0;
}

// ───────── annotations (22 §20) ─────────
// every value of a repeatable flag (`--tag a --tag b`); parseArgs keeps only the last
const repeated = (argv: string[], k: string) =>
  argv.flatMap((t, i) =>
    t === `--${k}` && argv[i + 1] !== undefined
      ? [argv[i + 1]]
      : t.startsWith(`--${k}=`)
        ? [t.slice(k.length + 3)]
        : [],
  );
// a time flag: ISO-8601, epoch seconds or milliseconds, or "now"
const timeFlag = (a: Args, k: string) => {
  const v = str(a, k);
  if (v === undefined) return undefined;
  const n = Number(v);
  const t =
    v === "now" ? Date.now() : Number.isFinite(n) ? (n < 1e11 ? n * 1000 : n) : Date.parse(v);
  if (Number.isNaN(t))
    throw new CliError(
      `--${k}: not a time: ${v}`,
      "use an ISO time (2026-12-24T18:00:00Z), epoch seconds, or now",
    );
  return new Date(t).toISOString();
};

async function annotate(p: Project, a: Args, argv: string[], io: Io): Promise<number> {
  const text = a._[1];
  if (!text) throw usage('ket annotate "<text>" [--at <time>] [--env <slug>] [--tag <t>]');
  const env = str(a, "env");
  const tags = repeated(argv, "tag");
  const r = await api(p, a, io).call<Obj>("annotations.create", {
    project_id: project(p, a),
    text,
    starts_at: timeFlag(a, "at"),
    ends_at: timeFlag(a, "end"),
    // "all": every env of the project; omitted: the project-wide default of the Op
    ...(env === undefined ? {} : { env_id: env === "all" ? null : env }),
    ...(tags.length ? { tags } : {}),
    url: str(a, "link"),
  });
  io.out(a.flags.json ? `${JSON.stringify(r)}\n` : `${r.id}\t${r.starts_at}\t${r.text}\n`);
  return 0;
}

async function listAnnotations(p: Project, a: Args, argv: string[], io: Io): Promise<number> {
  const tags = repeated(argv, "tag");
  const r = await api(p, a, io).call<{ annotations: Obj[] }>("annotations.list", {
    project_id: project(p, a),
    from: timeFlag(a, "from"),
    to: timeFlag(a, "to"),
    env_id: str(a, "env"),
    // arrays go as JSON text in a query string (a tag may hold a comma)
    tags: tags.length ? JSON.stringify(tags) : undefined,
    limit: 100,
  });
  if (a.flags.json) io.out(`${JSON.stringify(r.annotations)}\n`);
  else if (!r.annotations.length) io.out("no annotations\n");
  else
    for (const n of r.annotations)
      io.out(`${n.id}\t${n.starts_at}\t${n.kind}\t${(n.tags as string[]).join(",")}\t${n.text}\n`);
  return 0;
}

// ───────── sourcemaps / debug-files (06 §2.5.4) ─────────
const pathArg = (a: Args, io: Io, what: string) => {
  const p = a._[2];
  if (!p)
    throw new CliError(
      `the ${what} is missing`,
      `pass it as the last argument; ket help shows the command`,
    );
  return resolve(io.cwd, p);
};

async function sourcemaps(p: Project, a: Args, io: Io, sub: string): Promise<number> {
  const dir = pathArg(a, io, "build directory");
  if (sub === "inject") {
    const ps = inject(dir);
    for (const x of ps) io.out(`${x.debugId}  ${x.js}\n`);
    io.out(`${ps.length} file(s) carry a debug id\n`);
    return 0;
  }
  if (a.flags.inject) inject(dir);
  const release = str(a, "release");
  const dist = str(a, "dist");
  const data = bundle(dir, str(a, "url-prefix") ?? "~/", release, dist);
  await uploadArtifact(
    api(p, a, io),
    io.fetch ?? fetch,
    { project_id: project(p, a), type: "bundle", release, dist, name: `${basename(dir)}.zip` },
    data,
    a.flags.wait === true ? waitSeconds(a, 600) : 0,
    io.out,
  );
  return 0;
}

async function debugFiles(p: Project, a: Args, io: Io): Promise<number> {
  const file = pathArg(a, io, "debug file");
  const type = str(a, "type") ?? debugFileType(file);
  await uploadArtifact(
    api(p, a, io),
    io.fetch ?? fetch,
    { project_id: project(p, a), type, release: str(a, "release"), name: basename(file) },
    readFileSync(file),
    a.flags.wait === true ? waitSeconds(a, 600) : 0,
    io.out,
  );
  return 0;
}

// ───────── login ─────────
async function login(p: Project, a: Args, io: Io): Promise<number> {
  const url = serverUrl(p, str(a, "url"));
  const f = io.fetch ?? fetch;
  let token = str(a, "token");
  if (!token) {
    const meta = await f(`${url}/.well-known/oauth-authorization-server`)
      .then((r) => (r.ok ? (r.json() as Promise<Obj>) : ({} as Obj)))
      .catch((e) => {
        throw networkError(url, e);
      });
    if (
      typeof meta.device_authorization_endpoint === "string" &&
      typeof meta.token_endpoint === "string"
    ) {
      token = await deviceFlow(meta.device_authorization_endpoint, meta.token_endpoint, f, io);
    } else {
      io.out(
        `${url} offers no device login; create a personal access token in the dashboard and paste it.\n`,
      );
      token = (await (io.prompt ?? stdinPrompt)("token: ")).trim();
    }
  }
  if (!/^ket_(pat|sat)_/.test(token))
    throw new CliError(
      "this is not a CLI token: public, secret and AI keys do not work here",
      "use a personal access token (Account > Tokens) or a service account token: ket_pat_ or ket_sat_",
    );
  // a cheap authenticated call proves the token before it is stored
  if (p.config.project)
    await new Api({ url, token, fetch: io.fetch }).call("script_runtime.get", {
      project_id: p.config.project,
    });
  saveToken(url, token);
  io.out(`logged in to ${url}\n`);
  return 0;
}

async function deviceFlow(
  deviceUrl: string,
  tokenUrl: string,
  f: typeof fetch,
  io: Io,
): Promise<string> {
  const form = (o: Record<string, string>) => ({
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams(o).toString(),
  });
  const d = (await (
    await f(deviceUrl, form({ client_id: "ket-cli", scope: "scripts" }))
  ).json()) as {
    device_code: string;
    user_code: string;
    verification_uri: string;
    verification_uri_complete?: string;
    interval?: number;
    expires_in?: number;
  };
  io.out(
    `open ${d.verification_uri_complete ?? d.verification_uri} and enter the code ${d.user_code}\n`,
  );
  let interval = (d.interval ?? 5) * 1000;
  const stop = Date.now() + (d.expires_in ?? 600) * 1000;
  while (Date.now() < stop) {
    await sleep(interval);
    const r = (await (
      await f(
        tokenUrl,
        form({
          grant_type: "urn:ietf:params:oauth:grant-type:device_code",
          device_code: d.device_code,
          client_id: "ket-cli",
        }),
      )
    ).json()) as { access_token?: string; error?: string };
    if (r.access_token) return r.access_token;
    if (r.error === "slow_down") interval += 5000;
    else if (r.error !== "authorization_pending")
      throw new CliError(
        `login failed: ${r.error ?? "no token"}`,
        "run ket login again and approve the code, or pass --token",
      );
  }
  throw new CliError(
    "login timed out: nobody approved the code in time",
    "run ket login again, or pass --token ket_pat_…",
  );
}

async function stdinPrompt(q: string): Promise<string> {
  const rl = createInterface({ input: process.stdin, output: process.stderr });
  try {
    return await rl.question(q);
  } finally {
    rl.close();
  }
}

// ───────── init ─────────
const EXAMPLE = `// A Ket script (docs/plan/03-scripting-runtime.md §7). Hooks are assigned; capabilities are declared up front.
capabilities({ kv: "write" });

events.event("signup").trigger = async (ctx) => {
  if (!ctx.user) return;
  await ctx.user.kv.set("welcomed", true);
  ctx.log.info("welcomed", { user: ctx.user.id });
};
`;
const EXAMPLE_TEST = `import { fixtures, invoke, kv } from "@ket/script-test";

test("signup marks the user welcomed", async () => {
  const r = await invoke("events.trigger:signup", fixtures.event("signup"));
  expect(r.status).toBe("ok");
  expect(kv.get("usr_local000001", "welcomed")).toBe(true);
});
`;

function init(cwd: string, a: Args, io: Io): number {
  const dir = join(cwd, "ket");
  if (existsSync(join(dir, "ket.config.ts")) && !a.flags.force)
    throw new CliError("ket/ket.config.ts exists already", "keep it, or overwrite it with --force");
  const envs: Record<string, string> = {};
  for (const e of (str(a, "env") ?? "").split(",")) {
    const [slug, id] = e.split("=");
    if (slug && id) envs[slug.trim()] = id.trim();
  }
  const cfg = {
    url: str(a, "url") ?? "http://localhost:4000",
    project: str(a, "project") ?? "prj_…",
    environments: Object.keys(envs).length ? envs : { dev: "env_…", production: "env_…" },
    defaultEnv: Object.keys(envs)[0] ?? "dev",
    dev: { config: {}, models: [{ alias: "default" }], clients: ["server", "web"] },
  };
  const w = (f: string, s: string) => {
    mkdirSync(dirname(join(dir, f)), { recursive: true });
    if (!existsSync(join(dir, f)) || a.flags.force) writeFileSync(join(dir, f), s);
  };
  w(
    "ket.config.ts",
    `// Ket project config: read by the ket CLI (docs/plan/03-scripting-runtime.md §15).\nexport default ${JSON.stringify(cfg, null, 2)};\n`,
  );
  w("scripts/welcome.ts", EXAMPLE);
  w("scripts/welcome.test.ts", EXAMPLE_TEST);
  w(
    "tsconfig.json",
    `${JSON.stringify({ extends: "@ket/script-types/tsconfig", include: ["scripts", ".ket"], exclude: ["scripts/**/*.test.ts"] }, null, 2)}\n`,
  );
  w(
    "tsconfig.test.json",
    `${JSON.stringify({ extends: "./tsconfig.json", compilerOptions: { types: ["@ket/script-types", "@ket/script-test/globals", "node"] }, include: ["scripts"], exclude: [] }, null, 2)}\n`,
  );
  w(
    "package.json",
    `${JSON.stringify(
      {
        name: "ket-scripts",
        private: true,
        type: "module",
        scripts: { dev: "ket dev", test: "ket scripts test", types: "ket types" },
        devDependencies: {
          "@ket/cli": VERSION,
          "@ket/script-test": VERSION,
          "@ket/script-types": VERSION,
        },
      },
      null,
      2,
    )}\n`,
  );
  w(".gitignore", ".ket/deps/\n.env.local\nnode_modules/\n");
  w(
    ".env.local",
    "# secrets for ket dev --local and ket scripts test, by name: alertsWebhook=https://…\n",
  );
  io.out(
    `created ${relative(cwd, dir) || "."}/: ket.config.ts, scripts/welcome.ts, tsconfig.json\nnext: npm i, then ket login, ket types, ket dev\n`,
  );
  return 0;
}

// ───────── types ─────────
async function types(p: Project, a: Args, io: Io): Promise<number> {
  io.out(`${await writeTypes(p, a, io)}\n`);
  return 0;
}

/** Fetches the project's types (Op script_types.generate) into .ket/env.d.ts; rewrites the file only on change. */
async function writeTypes(p: Project, a: Args, io: Io): Promise<string> {
  const env = str(a, "env") ?? p.config.defaultEnv;
  const input: Obj = { project_id: project(p, a) };
  if (env) input.env_id = envId(p, env);
  const r = await api(p, a, io).call<{ env_d_ts: string; counts: Record<string, number> }>(
    "script_types.generate",
    input,
  );
  const f = join(p.root, ".ket", "env.d.ts");
  const name = relative(io.cwd, f);
  if (existsSync(f) && readFileSync(f, "utf8") === r.env_d_ts) return `${name} unchanged`;
  mkdirSync(dirname(f), { recursive: true });
  writeFileSync(f, r.env_d_ts);
  const counts = Object.entries(r.counts ?? {})
    .map(([k, v]) => `${k} ${v}`)
    .join(", ");
  return `wrote ${name}${counts ? ` (${counts})` : ""}`;
}

// ───────── deps ─────────
function packageJson(dir: string): Obj | undefined {
  for (const d of [dir, dirname(dir)]) {
    const f = join(d, "package.json");
    if (existsSync(f)) return JSON.parse(readFileSync(f, "utf8")) as Obj;
  }
  return undefined;
}

/** esm.sh deps of a script, pinned in .ket/deps.lock.json (03 §15.2). Local node_modules win when installed. */
export async function scriptDeps(
  p: Project,
  imports: string[],
  o: { update?: boolean; fetch?: typeof fetch } = {},
) {
  const lockFile = join(p.root, ".ket", "deps.lock.json");
  const lock = existsSync(lockFile) ? (JSON.parse(readFileSync(lockFile, "utf8")) as Lock) : {};
  if (!imports.length) return { lock: {} as Lock, aliases: {} as Record<string, string> };
  const pkg = packageJson(p.root);
  const r = await resolveDeps(imports, {
    base: process.env.KET_ESM_URL,
    ranges: (pkg?.dependencies ?? {}) as Record<string, string>,
    lock,
    update: o.update,
    dir: join(p.root, ".ket"),
    fetch: o.fetch,
  });
  mkdirSync(dirname(lockFile), { recursive: true });
  writeFileSync(lockFile, `${JSON.stringify({ ...lock, ...r.lock }, null, 2)}\n`);
  return r;
}

// ───────── dev ─────────
async function dev(p: Project, a: Args, io: Io): Promise<number> {
  const every = Number(str(a, "types-interval") ?? 30);
  if (!Number.isFinite(every) || every < 0)
    throw new CliError("--types-interval is not a number of seconds", "pass 0 (off) or more");
  const remote = a.flags.remote === true;
  const o: DevOptions = {
    port: str(a, "port") ? Number(str(a, "port")) : 8787,
    inspect: a.flags.inspect === true,
    shadow: a.flags.shadow === true,
    remote,
  };
  let client: Api | undefined;
  try {
    client = api(p, a, io);
  } catch (e) {
    if (remote || o.shadow) throw e;
  }
  if (client && p.config.project) {
    // 03 §15.2: same workerd as the server, or a warning
    const info = await client
      .call<{ workerd_version: string; api_versions: string[] }>("script_runtime.get", {
        project_id: p.config.project,
      })
      .catch(() => undefined);
    if (info && info.workerd_version !== workerdVersion())
      io.err(
        `warning: local workerd ${workerdVersion()} differs from the server's ${info.workerd_version}\n`,
      );
    if (info && !info.api_versions.includes("2026-11"))
      io.err("warning: the server does not build script API 2026-11\n");
    await writeTypes(p, a, io).catch(() => undefined);
  }
  const env = remote || o.shadow ? envId(p, str(a, "env")) : undefined;
  const session = await startDev(
    p,
    {
      ...o,
      api: client,
      envId: env,
      deps: (imports) => scriptDeps(p, imports, { fetch: io.fetch }),
    },
    io,
  );
  // 03 §15.2 re-run `ket types` on cfg: changes; shortcut: polls (no push channel for registry changes yet)
  // a tick is skipped while one is in flight; the first failure and the recovery are reported once
  let busy = false;
  let failing = false;
  const typesTimer =
    client && p.config.project && every > 0
      ? setInterval(
          () => {
            if (busy) return;
            busy = true;
            void writeTypes(p, a, io)
              .then((m) => {
                if (failing) io.err("types: refreshing again\n");
                failing = false;
                if (!m.endsWith(" unchanged")) io.out(`types: ${m}\n`);
              })
              .catch((e: Error) => {
                if (!failing) io.err(`types: refresh failed (retrying): ${e.message}\n`);
                failing = true;
              })
              .finally(() => (busy = false));
          },
          Math.min(every * 1000, 2 ** 31 - 1),
        )
      : undefined;
  await (io.until ?? new Promise((ok) => process.once("SIGINT", ok)));
  clearInterval(typesTimer);
  await session.stop();
  return 0;
}

// ───────── scripts list / test ─────────
function listScripts(p: Project, io: Io): number {
  const s = findScripts(p.scriptsDir);
  if (!s.length) io.out(`no scripts in ${relative(io.cwd, p.scriptsDir) || "."}\n`);
  for (const x of s) io.out(`${x.slug}\t${relative(io.cwd, x.entry)}\n`);
  return 0;
}

/** Runs the test files with node:test in a child Node, each file with its own local workerd (@ket/script-test). */
async function runTests(p: Project, pattern: string | undefined, io: Io): Promise<number> {
  const files = findTests(p.scriptsDir, pattern);
  if (!files.length) {
    io.out("no *.test.ts files found\n");
    return 0;
  }
  const scripts = localScripts(p.scriptsDir);
  let globals: string;
  try {
    globals = createRequire(join(p.root, "package.json")).resolve("@ket/script-test/globals");
  } catch {
    throw new CliError(
      "@ket/script-test is not installed in this project",
      "npm i -D @ket/script-test",
    );
  }
  let failed = 0;
  for (const f of files) {
    const script = scriptForTest(f, scripts);
    const code = await new Promise<number>((ok) => {
      const child = spawn(process.execPath, ["--test", "--import", pathToImport(globals), f], {
        cwd: p.root,
        // NODE_TEST_CONTEXT: a parent node:test run would make the child skip its files
        env: {
          ...process.env,
          NODE_TEST_CONTEXT: undefined,
          KET_SCRIPT: script?.entry ?? "",
          KET_PROJECT_ROOT: p.root,
        },
        stdio: ["ignore", "pipe", "pipe"],
      });
      child.stdout.on("data", (d: Buffer) => io.out(d.toString()));
      child.stderr.on("data", (d: Buffer) => io.err(d.toString()));
      child.on("exit", (c) => ok(c ?? 1));
    });
    if (code !== 0) failed++;
  }
  io.out(
    failed
      ? `${failed} of ${files.length} test files failed\n`
      : `${files.length} test files passed\n`,
  );
  return failed ? 1 : 0;
}

const pathToImport = (f: string) =>
  process.platform === "win32" ? `file:///${f.replace(/\\/g, "/")}` : f;

// ───────── push / deploy / rollback ─────────
function pick(p: Project, names: string[]): ScriptSource[] {
  const all = findScripts(p.scriptsDir);
  if (!names.length) return all;
  return names.map((n) => {
    const s = all.find((x) => x.slug === n);
    if (!s)
      throw new CliError(
        `no script ${n} in ${p.scriptsDir}`,
        `the scripts there: ${all.map((x) => x.slug).join(", ") || "none"}`,
      );
    return s;
  });
}

interface VersionOut {
  id: string;
  number: number;
  status: string;
  deps?: Obj;
  diagnostics?: {
    severity?: string;
    level?: string;
    message: string;
    file?: string;
    line?: number;
  }[];
}

async function ensureScript(c: Api, prj: string, { slug, external }: ScriptSource) {
  try {
    return await c.call<{ id: string }>("scripts.get", { project_id: prj, id: slug });
  } catch (e) {
    if (!(e instanceof ApiError) || e.status !== 404) throw e;
    return c.call<{ id: string }>("scripts.create", {
      project_id: prj,
      slug,
      name: slug,
      runtime: external ? "external" : undefined,
    });
  }
}

async function pushOne(p: Project, a: Args, io: Io, c: Api, s: ScriptSource): Promise<VersionOut> {
  const prj = project(p, a);
  await ensureScript(c, prj, s);
  // the lock the author tested with goes along, so the server pins the same versions (03 §15.2)
  const lockFile = join(p.root, ".ket", "deps.lock.json");
  const lock = existsSync(lockFile)
    ? (JSON.parse(readFileSync(lockFile, "utf8")) as Obj)
    : undefined;
  const pkg = s.external ? undefined : packageJson(s.kind === "dir" ? s.dir : p.root);
  let v = await c.call<VersionOut>("script_versions.create", {
    project_id: prj,
    script_id: s.slug,
    files: s.files(),
    entry: s.external ? undefined : s.entryName,
    package_json: pkg ? { dependencies: pkg.dependencies ?? {} } : undefined,
    lock: s.external ? undefined : lock,
    update_deps: a.flags["update-deps"] === true ? true : undefined,
    message: str(a, "message"),
  });
  for (let i = 0; v.status === "building" && i < 10; i++)
    v = await c.call<VersionOut>("script_versions.get", {
      project_id: prj,
      id: v.id,
      wait_ms: 30_000,
    });
  io.out(`${s.slug}: ${v.id} (#${v.number}) ${v.status}\n`);
  for (const [pkgName, d] of Object.entries((v.deps ?? {}) as Record<string, { version?: string }>))
    io.out(`  ${pkgName}@${d.version}\n`);
  for (const d of v.diagnostics ?? [])
    io.out(
      `  ${d.severity ?? d.level ?? "info"}: ${d.file ? `${d.file}${d.line ? `:${d.line}` : ""}: ` : ""}${d.message}\n`,
    );
  return v;
}

async function push(p: Project, a: Args, io: Io): Promise<number> {
  const c = api(p, a, io);
  let failed = 0;
  for (const s of pick(p, a._.slice(2)))
    if ((await pushOne(p, a, io, c, s)).status !== "ready") failed++;
  return failed ? 1 : 0;
}

async function deploy(p: Project, a: Args, io: Io): Promise<number> {
  const slug = a._[2];
  if (!slug) throw usage("ket scripts deploy <script> --env <slug>");
  const wait = waitSeconds(a, 60);
  const c = api(p, a, io);
  const prj = project(p, a);
  const env = envId(p, str(a, "env"));
  let version = str(a, "version");
  if (!version) {
    // no --version: push the working copy, then deploy what it built
    const s = pick(p, [slug])[0];
    const v = await pushOne(p, a, io, c, s);
    if (v.status !== "ready")
      throw new CliError(
        `${slug}: the version did not build (${v.status})`,
        "correct the errors above and run it again",
      );
    version = v.id;
  } else if (version === "latest") {
    const l = await c.call<{ versions: VersionOut[] }>("script_versions.list", {
      project_id: prj,
      script_id: slug,
      status: "ready",
      limit: 1,
    });
    if (!l.versions[0])
      throw new CliError(
        `${slug} has no ready version`,
        `push one first: ket scripts push ${slug}`,
      );
    version = l.versions[0].id;
  }
  const canary = str(a, "canary");
  const d = await c.call<{ id: string; status: string; track: string; rollout_bp: number }>(
    "scripts.deploy",
    {
      env_id: env,
      script_id: slug,
      version_id: version,
      ...(canary ? { track: "canary", rollout_bp: Math.round(Number(canary) * 100) } : {}),
      reason: str(a, "message"),
    },
  );
  io.out(
    `${slug}: deployed ${version} to ${str(a, "env") ?? env} as ${d.id} (${d.track}${d.track === "canary" ? ` ${d.rollout_bp / 100} %` : ""}, ${d.status})\n`,
  );
  if (a.flags.wait) return waitHealthy(c, env, slug, d.id, io, wait);
  return 0;
}

/** `--wait` (03 §15.1): until the deployment is active and live on the nodes, or it was rolled back/quarantined. */
async function waitHealthy(
  c: Api,
  env: string,
  slug: string,
  id: string,
  io: Io,
  seconds: number,
): Promise<number> {
  for (let i = 0; i < seconds; i++) {
    const l = await c.call<{ deployments: { id: string; status: string }[] }>(
      "script_deployments.list",
      { env_id: env, script_id: slug, limit: 20 },
    );
    const d = l.deployments.find((x) => x.id === id);
    if (d?.status === "active") {
      io.out(`${slug}: ${id} is healthy\n`);
      return 0;
    }
    if (d && ["rolled_back", "quarantined", "superseded"].includes(d.status)) {
      io.err(`${slug}: ${id} is ${d.status}\n`);
      return 1;
    }
    await sleep(1000);
  }
  io.err(`${slug}: ${id} did not become active within ${seconds} s\n`);
  return 1;
}

async function rollback(p: Project, a: Args, io: Io): Promise<number> {
  const slug = a._[2];
  if (!slug) throw usage("ket scripts rollback <script> --env <slug> [--to <version>]");
  const d = await api(p, a, io).call<{ id: string; version_id: string }>("scripts.rollback", {
    env_id: envId(p, str(a, "env")),
    script_id: slug,
    to_version_id: str(a, "to"),
    reason: str(a, "message"),
  });
  io.out(`${slug}: rolled back to ${d.version_id} (${d.id})\n`);
  return 0;
}

// ───────── scratch (03 §22) ─────────
interface ScratchEvent {
  id: number;
  event: "log" | "call" | "result" | "error" | "done";
  ts: number;
  data: Obj;
}

async function scratch(p: Project, a: Args, io: Io): Promise<number> {
  const file = a._[1];
  if (!file) throw usage("ket scratch <file> [--env <slug>] [--write] [--context <kind>:<id>]");
  const source = readFileSync(join(io.cwd, file), "utf8");
  const lang = /\.(m|c)?jsx?$/.test(file) ? "js" : "ts";
  const c = api(p, a, io);
  const env = envId(p, str(a, "env"));
  const save = str(a, "save");
  if (save) {
    const r = await c.call<{ script: { id: string }; version: { id: string; status: string } }>(
      "scripts.scratch_promote",
      { env_id: env, source, lang, slug: save, message: `ket scratch ${file}` },
    );
    io.out(`saved as ${r.script.id} version ${r.version.id} (${r.version.status})\n`);
    return 0;
  }
  const ctx = str(a, "context");
  const [kind, ...id] = ctx?.split(":") ?? [];
  const run = await c.call<{ run_id: string; read_only: boolean }>("scripts.scratch_run", {
    env_id: env,
    source,
    lang,
    allow_writes: a.flags.write === true,
    confirm: a.flags.confirm === true ? true : undefined,
    context: ctx ? { kind, id: id.join(":") } : undefined,
    args: str(a, "args") ? JSON.parse(str(a, "args") as string) : undefined,
    timeout_ms: str(a, "timeout") ? Number(str(a, "timeout")) : undefined,
  });
  if (!a.flags.json)
    io.err(`${run.run_id}${run.read_only ? " (read-only)" : " (writes allowed)"}\n`);
  const ctl = new AbortController();
  void io.until?.then(() => {
    ctl.abort();
    void c.call("scripts.scratch_cancel", { env_id: env, run_id: run.run_id }).catch(() => {});
  });
  const path = `/api/v1/environments/${encodeURIComponent(env)}/scratch_runs/${encodeURIComponent(run.run_id)}/stream`;
  let last = 0;
  let status = "";
  // the run keeps its events 10 min: a dropped stream resumes after the last id it saw
  for (let attempt = 0; !status && attempt < 5 && !ctl.signal.aborted; attempt++) {
    try {
      for await (const f of c.sse(`${path}?after=${last}`, ctl.signal)) {
        if (f.event === "error" && !f.data.startsWith('{"id"'))
          throw new CliError(`stream: ${f.data}`, "run it again");
        const ev = JSON.parse(f.data) as ScratchEvent;
        last = ev.id;
        if (a.flags.json) io.out(`${JSON.stringify(ev)}\n`);
        else printScratch(ev, io);
        if (ev.event === "done") status = String(ev.data.status);
      }
    } catch (e) {
      if (ctl.signal.aborted) break;
      if (e instanceof ApiError) throw e;
      await sleep(500);
    }
  }
  if (!status) io.err(`${run.run_id}: the stream ended before the run did\n`);
  return status === "ok" ? 0 : 1;
}

function printScratch(ev: ScratchEvent, io: Io): void {
  const d = ev.data;
  switch (ev.event) {
    case "log":
      io.out(
        `${String(d.level).padEnd(5)} ${d.message}${d.attrs ? ` ${JSON.stringify(d.attrs)}` : ""}\n`,
      );
      break;
    case "call":
      io.err(`  → ${d.op} ${d.status} ${Math.round(Number(d.us) / 100) / 10} ms\n`);
      break;
    case "result":
      io.out(`${JSON.stringify(d.value, null, 2)}\n`);
      break;
    case "error":
      io.err(`error: ${d.name}: ${d.message}\n${d.stack ? `${d.stack}\n` : ""}`);
      for (const x of (d.diagnostics as Obj[] | undefined) ?? [])
        io.err(`  ${x.file ?? ""}${x.line ? `:${x.line}` : ""} ${x.message}\n`);
      break;
    case "done":
      io.err(
        `${d.status} in ${d.wall_ms} ms${d.bridge_calls != null ? `, ${d.bridge_calls} bridge calls` : ""}\n`,
      );
      break;
  }
}

// ───────── logs / replay / dead letters ─────────
async function logs(p: Project, a: Args, io: Io): Promise<number> {
  const slug = a._[2];
  if (!slug) throw usage("ket scripts logs <script> --env <slug>");
  const c = api(p, a, io);
  const env = envId(p, str(a, "env"));
  const script = await c.call<{ id: string }>("scripts.get", {
    project_id: project(p, a),
    id: slug,
  });
  const limit = str(a, "limit") ? Number(str(a, "limit")) : 50;
  if (str(a, "status")) {
    const r = await c.call<{ invocations: Obj[] }>("script_invocations.list", {
      env_id: env,
      script_id: script.id,
      status: str(a, "status")?.split(","),
      limit,
    });
    for (const i of r.invocations)
      io.out(
        `${i.ts} ${i.inv_id} ${i.hook} ${i.status}${i.error ? ` ${JSON.stringify(i.error)}` : ""}\n`,
      );
  } else {
    const r = await c.call<{
      logs: { ts: string; level: string; inv_id: string | null; message: string }[];
    }>("script_logs.query", {
      env_id: env,
      script_id: script.id,
      limit,
    });
    for (const l of [...r.logs].reverse())
      io.out(`${l.ts} ${l.level.padEnd(5)} ${l.inv_id ?? "-"} ${l.message}\n`);
  }
  if (!a.flags.follow) return 0;
  // live: the tail stream of script log lines (03 §14.2), filtered to this script
  const ctl = new AbortController();
  void io.until?.then(() => ctl.abort());
  try {
    for await (const f of c.sse(
      `/api/v1/environments/${encodeURIComponent(env)}/events/tail?stream=scripts`,
      ctl.signal,
    )) {
      if (f.event === "error")
        throw new CliError(
          `tail: ${f.data}`,
          "run it again; without --follow it prints the stored logs",
        );
      if (f.event !== "rows") continue;
      for (const r of (JSON.parse(f.data) as { rows: Obj[] }).rows)
        if (!r.script_id || r.script_id === script.id)
          io.out(`${r.ts} ${String(r.level ?? "").padEnd(5)} ${r.inv_id ?? "-"} ${r.message}\n`);
    }
  } catch (e) {
    if (!ctl.signal.aborted) throw e;
  }
  return 0;
}

async function replay(p: Project, a: Args, io: Io): Promise<number> {
  const ref = a._[2];
  if (!ref || !/^(inv|evt)_/.test(ref))
    throw usage("ket scripts replay <inv_…|evt_…> --env <slug> [--local]");
  const c = api(p, a, io);
  const env = envId(p, str(a, "env"));
  if (!a.flags.local) {
    const r = await c.call<Obj>("scripts.test", {
      env_id: env,
      from: ref.startsWith("inv_") ? { inv_id: ref } : { event_id: ref },
    });
    io.out(`${JSON.stringify(r, null, 2)}\n`);
    return r.status === "ok" ? 0 : 1;
  }
  // --local: the captured ctx against the working copy, in local workerd
  if (!ref.startsWith("inv_"))
    throw new CliError(
      "--local replays a captured invocation, not an event",
      "pass an inv_… id (ket scripts logs <script> --status error lists them)",
    );
  const got = await c.call<{
    invocation: { hook: string; script_id: string | null };
    capture: { ctx: Obj; output?: Obj } | null;
  }>("script_invocations.get", { env_id: env, inv_id: ref });
  if (!got.capture)
    throw new CliError(
      `${ref} has no captured ctx: failures always do, ok invocations are sampled`,
      "pass the id of a failed invocation, or replay it on the server without --local",
    );
  const rt = await LocalRuntime.start();
  try {
    seedWorld(rt, p);
    const all = localScripts(p.scriptsDir);
    for (const s of all) await rt.load(s.slug, s.entry);
    const r = await rt.invoke(got.invocation.hook, got.capture.ctx);
    io.out(`${JSON.stringify({ local: r, original: got.capture.output ?? null }, null, 2)}\n`);
    return r.status === "ok" ? 0 : 1;
  } finally {
    await rt.stop();
  }
}

async function deadLetters(p: Project, a: Args, io: Io): Promise<number> {
  const c = api(p, a, io);
  const env = envId(p, str(a, "env"));
  const retry = str(a, "retry");
  if (retry) {
    await c.call("script_dead_letters.retry", { env_id: env, id: retry });
    io.out(`retrying ${retry}\n`);
    return 0;
  }
  const r = await c.call<{ dead_letters: Obj[] }>("script_dead_letters.list", {
    env_id: env,
    limit: 50,
  });
  if (!r.dead_letters.length) io.out("no dead letters\n");
  for (const d of r.dead_letters)
    io.out(`${d.id}\t${d.hook}\tattempts ${d.attempts}\t${d.discarded_at ?? ""}\n`);
  return 0;
}
