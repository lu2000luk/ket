// The script, webhook, bill and env panels' logic (30 §8.6–§8.8, §17): the owner examples and every recipe run in
// the runner with their expected effects, signing matches the vectors `Ket.Webhooks` is tested with, the bill check
// prints what `ket-setup --bill … --dry-run` prints, and the `.env` check speaks `Ket.Config`'s messages.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { beforeAll, describe, expect, it } from "vitest";
import { run as setupCli } from "../../../packages/setup-cli/src/cli.ts";
import { memTerm } from "../../../packages/setup-cli/src/term.ts";
import { makeUi } from "../../../packages/setup-cli/src/tui.ts";
import { bridgeOp } from "../app/mock/bridge-op.ts";
import { buildMock } from "../app/mock/build.ts";
import { createEngine, type Engine } from "../app/mock/engine.ts";
import { fromMock } from "../app/mock/node.ts";
import { compile, type Run, type RunInput, runScript } from "../app/runner/core.ts";
import { type Expect, fixturesFor, resolveTokens } from "../app/runner/presets.ts";
import { createHash as shimHash } from "../app/runner/shims/crypto.ts";
import { checkBill, startBill } from "../app/tryit/bill-check.ts";
import { buildTryit, type TryitData } from "../app/tryit/build.ts";
import { checkEnv, DB_SCHEMES, typeError } from "../app/tryit/env-check.ts";
import { headers, sign, verify } from "../app/tryit/webhook-sig.ts";

type Obj = Record<string, unknown>;
const repo = resolve(fileURLToPath(new URL("../../..", import.meta.url)));
let data: TryitData;
let engine: Engine;

beforeAll(() => {
  data = buildTryit(repo);
  const mock = buildMock(
    join(repo, "server/priv/openapi/ket.json"),
    join(repo, "docs/reference/data"),
    "test",
  );
  engine = createEngine(fromMock(mock));
}, 120_000);

const go = (input: Omit<RunInput, "families">) =>
  runScript(
    { ...input, families: data.hooks.families },
    { op: (op, args) => bridgeOp(engine, op, args) },
  );

/** `expected` within `actual`: objects key by key, arrays and scalars equal. */
function within(actual: unknown, expected: unknown): boolean {
  if (expected && typeof expected === "object" && !Array.isArray(expected))
    return (
      !!actual &&
      typeof actual === "object" &&
      Object.entries(expected).every(([k, v]) => within((actual as Obj)[k], v))
    );
  return JSON.stringify(actual) === JSON.stringify(expected);
}

function check(r: Run, e: Expect) {
  expect(r.status, JSON.stringify(r.error)).toBe("ok");
  if ("result" in e) expect(within(r.result, e.result), JSON.stringify(r.result)).toBe(true);
  const some = (got: unknown[], want: Obj[] | undefined, what: string) => {
    if (!want) return;
    if (!want.length) expect(got, what).toEqual([]);
    for (const w of want)
      expect(
        got.some((g) => within(g, w)),
        `${what}: ${JSON.stringify(got)}`,
      ).toBe(true);
  };
  some(r.effects, e.effects, "effects");
  some(r.fetches, e.fetches, "fetches");
  if (e.triggered) expect(r.triggered.map((t) => t.name)).toEqual(e.triggered);
  if (e.ops) {
    const ops = r.ops.map((o) => o.op);
    if (!e.ops.length) expect(ops).toEqual([]);
    for (const op of e.ops) expect(ops, op).toContain(op);
  }
  if (e.kv) expect(Object.assign({}, ...Object.values(r.kv))).toEqual(e.kv);
}

describe("script runner", () => {
  it("ships the four owner examples with presets", () => {
    const files = data.examples.map((e) => e.file);
    for (const n of [1, 2, 3, 4])
      expect(
        files.some((f) => f.includes(`owner-${n}-`)),
        String(n),
      ).toBe(true);
  });

  it("runs every example and recipe fixture with its expected effects", async () => {
    let fixtures = 0;
    for (const ex of data.examples)
      for (const f of fixturesFor(ex.hook, data.hooks.families, ex)) {
        const r = await go({
          code: ex.code,
          mode: "hook",
          hook: ex.hook,
          ctx: f.ctx,
          world: ex.world,
        });
        expect(r.hook, ex.file).toBe(ex.hook);
        if (f.expect) check(r, f.expect);
        fixtures++;
      }
    expect(fixtures).toBeGreaterThanOrEqual(8);
  }, 60_000);

  it("resolves relative-time tokens", () => {
    const now = Date.UTC(2026, 0, 10);
    expect(resolveTokens({ a: ["$ago:2h", "$ago-iso:1d", "x"] }, now)).toEqual({
      a: [now - 2 * 36e5, "2026-01-09T00:00:00.000Z", "x"],
    });
  });

  it("offers user variants when there is no preset", () => {
    const names = fixturesFor("events.trigger:signup", data.hooks.families).map((f) => f.name);
    expect(names[0]).toBe("Default");
    expect(names).toContain("No user");
    const def = fixturesFor("events.trigger:signup", data.hooks.families)[0].ctx;
    expect((def.event as Obj).name).toBe("signup");
  });

  it("runs a util's example as a script, with logs and spans", async () => {
    const r = await go({
      code: 'const h = await utils.hash("abc");\nconsole.log("hash", h);\nreturn h;',
      mode: "auto",
    });
    expect(r.status, JSON.stringify(r.error)).toBe("ok");
    expect(r.hooks).toEqual([]);
    expect(r.logs.some((l) => l.msg.includes("hash"))).toBe(true);
  });

  it("answers an API Op the emulator lacks from the docs mock", async () => {
    expect(await bridgeOp(engine, "flags.list", {})).toMatchObject({ ok: true });
    expect(await bridgeOp(engine, "no.such_op", {})).toBeNull();
  });

  it("points errors at the reader's line", async () => {
    const thrown = await go({ code: 'const a = 1;\n\nthrow new Error("boom");', mode: "script" });
    expect(thrown.status).toBe("error");
    expect(thrown.error).toMatchObject({ message: "boom", line: 3 });
    const syntax = compile("const a: = 1;");
    expect("error" in syntax && syntax.error.line).toBe(1);
  });

  it("runs a keyed hook and records its effects", async () => {
    const r = await go({
      code: 'crash.report = async (ctx) => {\n  ctx.setPriority(4);\n  return "seen";\n};',
      mode: "auto",
      ctx: fixturesFor("crash.report", data.hooks.families)[0].ctx,
    });
    expect(r.hooks).toEqual(["crash.report"]);
    check(r, { result: "seen", effects: [{ t: "crash.set_priority" }] });
  });

  it("hashes like node in the crypto shim", () => {
    for (const s of ["", "abc", "ünïcødé ✓", "x".repeat(1000)])
      expect(shimHash("sha256").update(s).digest("hex")).toBe(
        createHash("sha256").update(s).digest("hex"),
      );
  });
});

describe("webhook signing", () => {
  const vectors = JSON.parse(
    readFileSync(join(repo, "server/test/fixtures/webhooks/standard_webhooks.json"), "utf8"),
  ) as {
    sign: {
      name: string;
      secret: string;
      id: string;
      timestamp: number;
      body: string;
      signature: string;
    }[];
    rotation: { secrets: string[]; id: string; timestamp: number; body: string; header: string };
    verify: {
      name: string;
      headers: Record<string, string>;
      body: string;
      secret: string;
      now: number;
      result: string;
    }[];
  };

  it("signs as Ket.Webhooks.sign", async () => {
    for (const v of vectors.sign)
      expect(await sign(v.secret, v.id, v.timestamp, v.body), v.name).toBe(v.signature);
  });

  it("puts both signatures in the header after a rotation", async () => {
    const r = vectors.rotation;
    expect((await headers(r.secrets, r.id, r.timestamp, r.body))["webhook-signature"]).toBe(
      r.header,
    );
  });

  it("verifies as Ket.Webhooks.Verify", async () => {
    for (const v of vectors.verify)
      expect((await verify(v.headers, v.body, v.secret, v.now)).result, v.name).toBe(v.result);
  });
});

describe("bill check", () => {
  const fixture = readFileSync(join(repo, "packages/setup-cli/test/fixtures/bill.toml"), "utf8");
  const cli = async (text: string) => {
    const term = memTerm([]);
    const code = await setupCli(
      ["--bill", "bill.toml", "--dry-run"],
      makeUi(term),
      {},
      {
        docker: async () => {
          throw new Error("a dry run never calls docker");
        },
        cwd: "/work",
        io: { exists: () => true, read: () => text, write: () => {} },
      },
    );
    return { code, out: term.output() };
  };

  it("prints the dry run's plan, line for line", async () => {
    const r = checkBill(fixture);
    const c = await cli(fixture);
    expect(c.code).toBe(0);
    expect(r.ok).toBe(true);
    if (r.ok) expect(`${r.lines.join("\n")}\n`).toBe(c.out);
  });

  it("starts the bill page's example as a valid bill", () => {
    const md = readFileSync(join(repo, "docs/reference/bill-toml.md"), "utf8");
    const toml = /```toml\n([\s\S]*?)```/.exec(md)?.[1] ?? "";
    expect(checkBill(startBill(toml))).toMatchObject({ ok: true });
  });

  it("fails with the CLI's message and exit code", async () => {
    for (const [from, to] of [
      ["public_port = 8080", "public_port = 99999"],
      ['kind = "sqlite"', 'kind = "mysql"'],
      ['memory = "4g"', 'memory = "4g"\nmemroy = "8g"'],
      ['tag = "0.1.0"', "tag = 0.1.0"],
    ]) {
      const text = fixture.replace(from, to);
      const r = checkBill(text);
      const c = await cli(text);
      expect(r.ok, to).toBe(false);
      if (r.ok) continue;
      expect(r.exit).toBe(c.code);
      expect(`✖ ${r.message}\n`).toBe(c.out);
    }
    const at = checkBill(fixture.replace('tag = "0.1.0"', "tag = 0.1.0"));
    expect(!at.ok && at.line).toBeGreaterThan(0);
  });
});

describe(".env check", () => {
  it("speaks Ket.Config's messages and knows every catalog type", () => {
    const config = readFileSync(join(repo, "server/lib/ket/config.ex"), "utf8");
    const repoEx = readFileSync(join(repo, "server/lib/ket/repo.ex"), "utf8");
    const schemes = /@schemes \[([^\]]*)\]/
      .exec(repoEx)?.[1]
      .match(/"[^"]+"/g)
      ?.map((x) => JSON.parse(x));
    expect(DB_SCHEMES).toEqual(schemes);
    // one invalid value per type the check validates; the rest Ket.Config checks at boot only
    const bad: Record<string, string> = {
      boolean: "yes",
      port: "70000",
      "integer ≥ 1": "0",
      "integer ≥ 0": "-1",
      "number 0–1": "2",
      "absolute path": "rel",
      "storage URL": "s3x",
      URL: "nope",
      "database URL": "mysql://h/db",
      "instance, public or URL": "ftp://h",
    };
    const open = new Set([
      "secret",
      "keyring",
      "KMS URI",
      "role list",
      "enum",
      "string",
      "identifier",
      "CIDR and preset list",
      "CIDR list",
      "header list",
      "field=header list",
    ]);
    for (const v of data.config.vars) {
      if (v.values?.length || open.has(v.type)) continue;
      const bounds = /^integer (\d+)–(\d+)$/.exec(v.type);
      if (bounds) {
        const [, min, max] = bounds;
        const said = `an integer from ${min} to ${max}`;
        expect([min, max].map((x) => typeError(v, x))).toEqual([null, null]);
        expect(typeError(v, String(Number(max) + 1))).toBe(said);
        expect(typeError(v, "x")).toBe(said);
        expect(config).toContain('"an integer from #{min} to #{max}"');
        continue;
      }
      expect(Object.keys(bad), `a new type ${v.type}: validate it in env-check.ts`).toContain(
        v.type,
      );
      const msg = typeError(v, bad[v.type]);
      expect(msg, v.name).not.toBeNull();
      const elixir = v.type === "database URL" ? '"a URL with scheme #{' : `"${msg}"`;
      expect(config, `${v.name}: "${msg}" is not Ket.Config's message`).toContain(elixir);
    }
  });

  it("reports unknown names, types, secrets and missing required ones", () => {
    const { vars } = data.config;
    const r = checkEnv(
      [
        "# comment",
        "KET_PUBLIC_URL=https://ket.example.com",
        "KET_HTTP_PORT=80800",
        "KET_HTTP_PROT=8080",
        "KET_SECRET_KEY_BASE=abc",
        "KET_ANALYTICS_DB=duckdb",
        "OTHER_SERVICE=1",
        "KET_HTTP_PORT=8081",
      ].join("\n"),
      vars,
    );
    const by = (name: string) => r.problems.filter((p) => p.name === name).map((p) => p.message);
    expect(by("KET_HTTP_PORT")).toContain("must be an integer port between 0 and 65535");
    expect(by("KET_HTTP_PORT")).toContain("set twice: the last value wins");
    expect(by("KET_HTTP_PROT")[0]).toMatch(/did you mean KET_HTTP_PORT/);
    expect(by("KET_SECRET_KEY_BASE")[0]).toMatch(/KET_SECRETS_DIR/);
    expect(by("OTHER_SERVICE")).toEqual([]);
    expect(by("KET_APP_DB_URL")).toEqual(["required and not set"]);
    // ClickHouse's URL is required only with clickhouse
    expect(by("KET_CH_URL")).toEqual([]);
    expect(checkEnv("", vars).problems.some((p) => p.name === "KET_CH_URL")).toBe(true);
    const eff = Object.fromEntries(r.effective.map((e) => [e.name, e]));
    expect(eff.KET_HTTP_PORT).toMatchObject({ value: "8081", source: "set" });
    expect(eff.KET_ADMIN_PORT).toMatchObject({ source: "default" });
  });
});
