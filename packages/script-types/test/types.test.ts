// The owner's examples (03 §8) and the *.test-d.ts assertions compile under tsc --strict, with and without generated
// types; the examples are the plan's text; a `ket types` output in the server's format type-checks too.
import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import ts from "typescript";

const here = (p: string) => fileURLToPath(new URL(p, import.meta.url));
const root = here("../../../");

function diagnostics(configPath: string, extra: string[] = []): string[] {
  const cfg = ts.getParsedCommandLineOfConfigFile(
    configPath,
    {},
    {
      ...ts.sys,
      onUnRecoverableConfigFileDiagnostic: (d) => {
        throw new Error(ts.flattenDiagnosticMessageText(d.messageText, "\n"));
      },
    },
  );
  assert.ok(cfg);
  const program = ts.createProgram([...cfg.fileNames, ...extra], cfg.options);
  return ts.getPreEmitDiagnostics(program).map((d) => {
    const msg = ts.flattenDiagnosticMessageText(d.messageText, " ");
    if (!d.file || d.start === undefined) return msg;
    const { line } = d.file.getLineAndCharacterOfPosition(d.start);
    return `${d.file.fileName}:${line + 1}: TS${d.code} ${msg}`;
  });
}

test("owner examples and assertions type-check without generated types", () => {
  assert.deepEqual(diagnostics(here("tsconfig.untyped.json")), []);
});

test("owner examples and assertions type-check with the generated-types fixture", () => {
  assert.deepEqual(diagnostics(here("tsconfig.typed.json")), []);
});

test("the examples are the plan's 03 §8 blocks, verbatim", () => {
  const plan = readFileSync(join(root, "docs/plan/03-scripting-runtime.md"), "utf8").replace(
    /\r\n/g,
    "\n",
  );
  const sec = plan.slice(plan.indexOf("## 8. The owner"), plan.indexOf("## 9. Build"));
  const blocks = [...sec.matchAll(/```ts\n([\s\S]*?)```/g)].map((m) => m[1]);
  // examples/ also holds tryit.json (the docs site's runner presets)
  const files = readdirSync(here("../examples"))
    .filter((f) => f.endsWith(".ts"))
    .sort();
  assert.equal(files.length, 4);
  files.forEach((f, i) => {
    const body = readFileSync(here(`../examples/${f}`), "utf8").replace(/\r\n/g, "\n");
    assert.equal(body.split("\n").slice(1).join("\n"), `${blocks[i]}export {};\n`, f);
  });
});

test("misuse is reported: the checks are not vacuous", () => {
  const dir = mkdtempSync(join(tmpdir(), "script-types-"));
  try {
    const f = join(dir, "bad.ts").replaceAll("\\", "/");
    writeFileSync(
      f,
      `crash.report = async (ctx) => { ctx.setPriority("5"); };\nevents.event("eventId").trigger = async (ctx) => { const n: number = ctx.event.props.plan; };\nexport {};\n`,
    );
    const errs = diagnostics(here("tsconfig.typed.json"), [f]).filter((d) => d.startsWith(f));
    assert.equal(errs.length, 2, errs.join("\n"));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("the peer types the server generates (Ket.Ops.TsSchemaTest's golden) type-check a sample script", () => {
  const dir = mkdtempSync(join(tmpdir(), "script-types-"));
  try {
    const use = join(dir, "use.ts").replaceAll("\\", "/");
    writeFileSync(
      use,
      `capabilities({ ketPeers: { partner: "write" }, obs: "read" });
schedules.cron("sync", "0 * * * *").run = async () => {
  const partner = utils.ket.connect("partner");
  const { flags } = await partner.op("flags.list");
  const on = (flags ?? []).filter((f) => f.key?.startsWith("beta-"));
  await partner.op("computed.set", { key: "beta_flags", value: on.length });
  const u = await partner.op("users.get", { user_id: "usr_1" });
  const seen: string | null | undefined = u.last_seen;
  void seen;
};
export {};
`,
    );
    const bad = join(dir, "bad.ts").replaceAll("\\", "/");
    writeFileSync(
      bad,
      `const p = utils.ket.connect("partner");
void p.op("computed.set", { value: 1 });
void p.op("users.get");
void p.op("flags.list").then((r) => { const n: number = r.flags; void n; });
export {};
`,
    );
    const golden = here("env/ket-peers.d.ts");
    const check = (file: string) =>
      ts
        .getPreEmitDiagnostics(
          ts.createProgram([join(root, "packages/script-types/index.d.ts"), golden, file], {
            strict: true,
            noEmit: true,
            target: ts.ScriptTarget.ES2023,
            lib: ["lib.es2023.d.ts", "lib.webworker.d.ts"],
            types: [],
          }),
        )
        .map((d) => ts.flattenDiagnosticMessageText(d.messageText, " "));
    assert.deepEqual(check(use), []);
    assert.equal(check(bad).length, 3, check(bad).join("\n"));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("a `ket types` output in the server's format (Op script_types.generate) type-checks", () => {
  const dir = mkdtempSync(join(tmpdir(), "script-types-"));
  try {
    const env = join(dir, "env.d.ts");
    // Ket.Ops.ScriptTypes.Generate.render/1: JSON string keys, sorted, one line per register key
    writeFileSync(
      env,
      `// Generated by \`ket types\` (Op script_types.generate). Do not edit.\ndeclare global { namespace Ket { interface Register {\n  events: { "signup": Ket.JsonObject; "we\\"ird": Ket.JsonObject };\n  secrets: "alertsWebhook";\n  clients: "server" | "web";\n  connectors: { "kv": "redis"; "main": "postgres" };\n  computed: { "pricing:discount": number };\n  cohorts: "power users";\n  platforms: "server" | "web";\n  flags: { "new-checkout": boolean; "pricing-page": "a" | "b" | "control" };\n} } }\nexport {};\n`,
    );
    const use = join(dir, "use.ts");
    writeFileSync(
      use,
      `events.event("signup").trigger = async (ctx) => { const r: Ket.RedisClient = utils.app.db("kv"); void r; void ctx; };\nexport {};\n`,
    );
    const program = ts.createProgram([join(root, "packages/script-types/index.d.ts"), env, use], {
      strict: true,
      noEmit: true,
      target: ts.ScriptTarget.ES2023,
      lib: ["lib.es2023.d.ts", "lib.webworker.d.ts"],
      types: [],
    });
    assert.deepEqual(
      ts
        .getPreEmitDiagnostics(program)
        .map((d) => ts.flattenDiagnosticMessageText(d.messageText, " ")),
      [],
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
