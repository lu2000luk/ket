// The try-it mock (30 §17 "Mock"): routing over the real ket.json, Ket's problem shape, the store, idempotency,
// confirm, dry runs, long-running Ops, the error picker, determinism, the MCP goldens, code samples and forms.
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";
import { beforeAll, describe, expect, it } from "vitest";
import { buildMock, type Mock, validatorModules } from "../app/mock/build.ts";
import { canonical, createEngine, type Engine } from "../app/mock/engine.ts";
import { fieldsOf, formInput } from "../app/mock/fields.ts";
import { isTypeId, prng, typeId } from "../app/mock/ids.ts";
import { createMcp, toolResult } from "../app/mock/mcp.ts";
import { fromMock } from "../app/mock/node.ts";
import { toRequest } from "../app/mock/request.ts";
import { sample, sampleCtx } from "../app/mock/sample.ts";
import { JOB_MS } from "../app/mock/store.ts";
import type { Obj } from "../app/mock/types.ts";
import { codeSample, mcpSnippets, SAMPLE_LANGS } from "../app/tryit/samples.ts";

const repo = resolve(fileURLToPath(new URL("../../..", import.meta.url)));
const T0 = Date.UTC(2026, 5, 1);
let mock: Mock;
let clock = T0;
let engine: Engine;
let env: string;
let project: string;
const SK = { authorization: "Bearer ket_sk_mock" };
const PAT = { authorization: "Bearer ket_pat_mock" };

const fresh = () => createEngine({ ...fromMock(mock), now: () => clock });

beforeAll(() => {
  mock = buildMock(
    join(repo, "server/priv/openapi/ket.json"),
    join(repo, "docs/reference/data"),
    "test",
  );
  env = mock.index.defaults.env;
  project = mock.index.defaults.project;
}, 120_000);

describe("routing", () => {
  beforeAll(() => {
    engine = fresh();
  });

  it("routes every Op's own path to it", () => {
    const ops = Object.values(mock.tags).flatMap((t) => Object.values(t.ops));
    expect(ops.length).toBe(mock.index.routes.length);
    for (const op of ops) {
      const r = engine.route(op.id);
      expect(r, op.id).not.toBeNull();
      const path = op.path.replace(/\{(\w+)\}/g, (_, n) => `x${n}`);
      expect(r?.re.test(path), op.id).toBe(true);
    }
  });

  it("prefers a literal segment over a parameter", async () => {
    const r = await engine.rest({
      method: "POST",
      url: `/api/v1/environments/${env}/flags/evaluate`,
      headers: SK,
      body: "{}",
    });
    expect(r.op).toBe("flags.evaluate");
  });

  it("prefers a parameter with a suffix over a plain one", async () => {
    const r = await engine.rest({ method: "GET", url: "/p/v1/dsr/status/abc.json", headers: {} });
    expect(r.op).toBe("edge.p_v1_dsr_status_token_json.get");
  });

  it("answers 404 for no route and 405 for another method", async () => {
    const a = await engine.rest({ method: "GET", url: "/api/v1/nope", headers: SK });
    expect(a.status).toBe(404);
    expect(a.headers["content-type"]).toBe("application/problem+json");
    expect(a.body).toMatchObject({
      type: "urn:ket:error:not_found",
      code: "not_found",
      status: 404,
    });
    const b = await engine.rest({
      method: "DELETE",
      url: `/api/v1/environments/${env}/flags/evaluate`,
      headers: SK,
    });
    expect(b.status).toBe(405);
  });
});

describe("auth and validation", () => {
  beforeAll(() => {
    engine = fresh();
  });

  it("needs a known key except on public Ops", async () => {
    const url = `/api/v1/environments/${env}/flags`;
    expect((await engine.rest({ method: "GET", url })).status).toBe(401);
    expect(
      (await engine.rest({ method: "GET", url, headers: { authorization: "Bearer ket_sk_real" } }))
        .status,
    ).toBe(401);
    expect((await engine.rest({ method: "GET", url, headers: SK })).status).toBe(200);
    expect((await engine.rest({ method: "GET", url: "/api/v1/instance" })).status).toBe(200);
  });

  it("keeps a secret key in its environment and out of org Ops", async () => {
    const r = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags`,
      headers: { authorization: "Bearer ket_sk_mock_other_env" },
    });
    expect(r.status).toBe(403);
    expect(r.body).toMatchObject({ code: "forbidden", details: { env_id: env } });
  });

  it("answers invalid input in Ket's problem shape", async () => {
    const r = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags?limit=abc`,
      headers: SK,
    });
    expect(r.status).toBe(400);
    const body = r.body as Obj;
    expect(body).toMatchObject({
      type: "urn:ket:error:invalid_input",
      code: "invalid_input",
      status: 400,
    });
    expect(isTypeId(body.request_id, "req")).toBe(true);
    expect((body.details as Obj).errors).toEqual(
      expect.arrayContaining([expect.objectContaining({ path: "/limit" })]),
    );
    const bad = await engine.rest({
      method: "POST",
      url: `/api/v1/projects/${project}/flags`,
      headers: SK,
      body: "[1]",
    });
    expect(bad.status).toBe(400);
  });

  it("sends the request headers Ket sends", async () => {
    const r = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags`,
      headers: { ...SK, "x-request-id": "abc-1" },
    });
    expect(isTypeId(r.headers["ket-request-id"], "req")).toBe(true);
    expect(r.headers["x-request-id"]).toBe("abc-1");
    expect(r.headers["ratelimit-limit"]).toBeDefined();
  });
});

describe("store", () => {
  beforeAll(() => {
    engine = fresh();
  });
  const create = (key: string, headers: Obj = {}) =>
    engine.rest({
      method: "POST",
      url: `/api/v1/projects/${project}/flags`,
      headers: { ...PAT, ...(headers as Record<string, string>) },
      body: JSON.stringify({ key, name: key, value_type: "boolean" }),
    });

  it("creates with a TypeID, reads it back and lists it", async () => {
    const r = await create("mock-one");
    expect(r.status).toBe(200);
    const out = r.body as Obj;
    const flag = (out.flag ?? out) as Obj;
    expect(isTypeId(flag.id)).toBe(true);
    const got = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags/mock-one`,
      headers: SK,
    });
    expect(got.status).toBe(200);
    const list = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags?limit=200`,
      headers: SK,
    });
    const keys = ((list.body as Obj).flags as Obj[]).map((f) => f.key);
    expect(keys).toContain("mock-one");
  });

  it("pages with a cursor and never repeats an item", async () => {
    for (const k of ["page-a", "page-b", "page-c"]) await create(k);
    const seen: unknown[] = [];
    let after: unknown = null;
    for (let i = 0; i < 50; i++) {
      const q: string = after ? `&after=${after}` : "";
      const r = await engine.rest({
        method: "GET",
        url: `/api/v1/environments/${env}/flags?limit=2${q}`,
        headers: SK,
      });
      const body = r.body as Obj;
      const items = body.flags as Obj[];
      expect(items.length).toBeLessThanOrEqual(2);
      seen.push(...items.map((f) => f.id));
      after = body.next;
      if (!after) break;
    }
    expect(new Set(seen).size).toBe(seen.length);
    expect(seen.length).toBeGreaterThanOrEqual(4);
  });

  it("deletes, then answers not_found", async () => {
    const hooks = mock.tags.webhooks.ops;
    const m = { actor: { kind: "member" as const } };
    const made = await engine.call(
      "webhooks.create",
      hooks["webhooks.create"].examples[0].input,
      m,
    );
    expect(made.ok).toBe(true);
    const id = made.ok ? (made.output as Obj).id : null;
    expect(isTypeId(id, "whk")).toBe(true);
    const at = { org_id: mock.index.defaults.org, id };
    expect((await engine.call("webhooks.get", at, m)).ok).toBe(true);
    expect((await engine.call("webhooks.delete", at, m)).ok).toBe(true);
    const gone = await engine.call("webhooks.get", at, m);
    expect(gone.ok ? null : gone.error.code).toBe("not_found");
  });

  it("starts clean after reset", async () => {
    engine.reset();
    const got = await engine.rest({
      method: "GET",
      url: `/api/v1/environments/${env}/flags/mock-one`,
      headers: SK,
    });
    expect(got.status).toBe(404);
  });
});

describe("idempotency", () => {
  beforeAll(() => {
    engine = fresh();
  });
  const post = (key: string, idem: string) =>
    engine.rest({
      method: "POST",
      url: `/api/v1/projects/${project}/flags`,
      headers: { ...PAT, "idempotency-key": idem },
      body: JSON.stringify({ key, name: key, value_type: "boolean" }),
    });

  it("replays the same request and refuses another one", async () => {
    const a = await post("idem-a", "k1");
    const b = await post("idem-a", "k1");
    expect(b.status).toBe(a.status);
    expect(b.headers["idempotent-replayed"]).toBe("true");
    expect(canonical(b.body)).toBe(canonical(a.body));
    const c = await post("idem-b", "k1");
    expect(c.status).toBe(409);
    expect(c.body).toMatchObject({ code: "conflict" });
  });
});

describe("confirm, dry run, long-running Ops", () => {
  beforeAll(() => {
    engine = fresh();
    clock = T0;
  });

  it("asks an agent to confirm and lets a member through", async () => {
    const input = { project_id: project, key: "new-checkout" };
    const agent = await engine.call("flags.archive", input, { actor: { kind: "agent" } });
    expect(agent.ok).toBe(false);
    if (!agent.ok) {
      expect(agent.error.code).toBe("confirmation_required");
      expect(agent.error.details.confirm).toMatchObject({ op: "flags.archive" });
    }
    const confirmed = await engine.call("flags.archive", input, {
      actor: { kind: "agent" },
      confirmed: true,
    });
    expect(confirmed.ok).toBe(true);
  });

  it("does not change the store on a dry run", async () => {
    const op = mock.tags.ai.ops["ai_catalog.import"];
    const input = { ...(op.examples[0]?.input ?? { project_id: project }), dry_run: true };
    const before = canonical(engine.state().store);
    const r = await engine.call(op.id, input, { actor: { kind: "agent" } });
    expect(r.ok).toBe(true);
    expect(canonical(engine.state().store)).toBe(before);
  });

  it("settles a long-running Op after the job time", async () => {
    const op = mock.tags.ai.ops["ai_eval_runs.create"];
    const made = await engine.call(op.id, op.examples[0].input, { actor: { kind: "member" } });
    expect(made.ok).toBe(true);
    if (!made.ok) return;
    const out = made.output as Obj;
    const run = (out.run ?? out) as Obj;
    expect(isTypeId(run.id)).toBe(true);
    const read = () =>
      engine.call("ai_eval_runs.get", { env_id: env, id: run.id }, { actor: { kind: "member" } });
    const first = await read();
    const pending = first.ok ? canonical(first.output) : "";
    clock += JOB_MS + 1;
    const later = await read();
    expect(later.ok).toBe(true);
    if (later.ok) expect(canonical(later.output)).not.toBe(pending);
  });
});

describe("error picker", () => {
  it("answers every documented error of an Op with its status", async () => {
    engine = fresh();
    const op = mock.tags.flags.ops["flags.update"];
    const req = toRequest(op, op.examples[0]?.input ?? { env_id: env, key: "new-checkout" });
    for (const code of op.errors) {
      const r = await engine.rest(
        { ...req, headers: PAT, body: req.body ? JSON.stringify(req.body) : undefined },
        { error: code },
      );
      expect(r.status, code).toBe(mock.index.errors[code].status);
      expect(r.body, code).toMatchObject({ code, type: `urn:ket:error:${code}` });
      if (code === "rate_limited") expect(r.headers["retry-after"]).toBe("1");
    }
  });
});

describe("determinism", () => {
  it("samples and ids repeat for the same seed", () => {
    const op = mock.tags.flags.ops["flags.list"];
    const a = sample(op.response ?? undefined, sampleCtx(op.id, mock.tags.flags.schemas));
    const b = sample(op.response ?? undefined, sampleCtx(op.id, mock.tags.flags.schemas));
    expect(canonical(a)).toBe(canonical(b));
    expect(typeId("flg", T0, prng(7))).toBe(typeId("flg", T0, prng(7)));
    expect(isTypeId(typeId("flg", T0, prng(7)), "flg")).toBe(true);
  });

  it("answers a fresh engine the same way twice", async () => {
    const url = `/api/v1/environments/${env}/flags?limit=3`;
    const a = await fresh().rest({ method: "GET", url, headers: SK });
    const b = await fresh().rest({ method: "GET", url, headers: SK });
    expect(canonical(a.body)).toBe(canonical(b.body));
  });

  it("answers an example's input with that example", async () => {
    // flags.explain has no store: the answer is the example whose input matches
    const op = mock.tags.flags.ops["flags.explain"];
    const ex = op.examples[0];
    const r = await fresh().call(op.id, ex.input, { actor: { kind: "member" } });
    expect(r.ok && canonical(r.output)).toBe(canonical(ex.output));
  });
});

describe("validator chunks", () => {
  it("keep every tag's modules under the per-chunk budget", () => {
    for (const tag of Object.values(mock.tags)) {
      const copy = { ...tag, validators: {} };
      for (const [name, code] of Object.entries(validatorModules(copy)))
        expect(gzipSync(code).length, name).toBeLessThanOrEqual(60 * 1024);
    }
  }, 300_000);
});

describe("MCP shim", () => {
  const golden = JSON.parse(
    readFileSync(join(repo, "docs/reference/data/mcp.json"), "utf8"),
  ).goldens;

  it("answers each golden request as Ket.MCP does", async () => {
    const e = fresh();
    const mcp = createMcp(e, { toolset: fromMock(mock).toolset });
    for (const r of golden.requests) {
      const got = await mcp.handle(r.request, {
        era: r.era,
        profile: r.profile === "docs" ? "docs" : undefined,
        actor: false,
        version: r.request.params?.protocolVersion,
      });
      expect(canonical(got), r.name).toBe(canonical(r.response));
    }
  });

  it("formats Op results as tool results", () => {
    for (const r of golden.results) {
      const res =
        "ok" in r.op_result
          ? {
              ok: true as const,
              output: r.op_result.ok,
              status: 200,
              contentType: "application/json",
            }
          : {
              ok: false as const,
              error: {
                type: `urn:ket:error:${r.op_result.error.code}`,
                status: 400,
                code: r.op_result.error.code,
                title: r.op_result.error.message,
                cause: r.op_result.error.cause,
                fix: r.op_result.error.fix,
                details: r.op_result.error.details,
              },
            };
      expect(canonical(toolResult(res)), r.name).toBe(canonical(r.result));
    }
  });

  it("asks for an approval, then runs the approved call", async () => {
    const e = fresh();
    const mcp = createMcp(e, { toolset: fromMock(mock).toolset });
    const call = (args: Obj) =>
      mcp.handle(
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: { name: "flags_archive", arguments: args },
        },
        { era: "modern", toolsets: "all" },
      );
    const first = (await call({ project_id: project, key: "new-checkout" })) as Obj;
    const sc = (first.result as Obj).structuredContent as Obj;
    expect(JSON.stringify(first)).toContain("confirmation_required");
    const id = JSON.stringify(sc).match(/prp_[0-9a-z]{26}/)?.[0];
    expect(id).toBeTruthy();
    mcp.decide(id as string, true);
    const second = (await call({
      project_id: project,
      key: "new-checkout",
      confirmation_id: id,
    })) as Obj;
    expect((second.result as Obj).isError).not.toBe(true);
  });
});

describe("panels", () => {
  it("writes code samples with placeholders, never a real host or key", () => {
    const op = mock.tags.flags.ops["flags.create"];
    const input = { project_id: project, key: "k", name: "K", value_type: "boolean" };
    for (const { id } of SAMPLE_LANGS) {
      const code = codeSample(id, op, input, { idempotencyKey: "abc" });
      expect(code, id).toContain("<your-ket-url>");
      expect(code, id).toContain(
        id === "ts" ? "flags.create" : `/api/v1/projects/${project}/flags`,
      );
      expect(code, id).not.toMatch(/ket_sk_mock|localhost/);
    }
    expect(codeSample("curl", op, input)).toContain("-X POST");
    for (const s of mcpSnippets("flags")) expect(s.code).toContain("<your-ket-url>/mcp");
  });

  it("turns an Op's input into form fields and back", () => {
    const tag = mock.tags.flags;
    const op = tag.ops["flags.list"];
    const fields = fieldsOf(op.input, tag.schemas, op.params);
    const env_id = fields.find((f) => f.name === "env_id");
    expect(env_id).toMatchObject({ in: "path", required: true });
    const limit = fields.find((f) => f.name === "limit");
    expect(limit?.type).toBe("integer");
    const ok = formInput(fields, { env_id: env, limit: "5" });
    expect(ok).toEqual({ input: { env_id: env, limit: 5 }, errors: {} });
    expect(Object.keys(formInput(fields, { env_id: env, limit: "five" }).errors)).toEqual([
      "limit",
    ]);
    const req = toRequest(op, ok.input);
    expect(req.url).toBe(`/api/v1/environments/${env}/flags?limit=5`);
  });
});
