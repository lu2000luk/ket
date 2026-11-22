import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { generate, OUT, SPEC } from "../scripts/generate.mjs";
import { routes } from "../src/index.ts";
import { createMockClient } from "../src/mock.ts";
import { invalidates, invalidatesKinds, opInfiniteQuery, opQuery } from "../src/query.ts";

const spec = JSON.parse(readFileSync(SPEC, "utf8"));

test("src/generated.ts is current with server/priv/openapi/ket.json", () => {
  assert.equal(
    readFileSync(OUT, "utf8"),
    generate(readFileSync(SPEC, "utf8")),
    "stale: run `pnpm --filter @ket/api generate`",
  );
});

test("one route per Op operation of the document, at its method and path", () => {
  const ops = [];
  for (const [path, item] of Object.entries(spec.paths) as Array<
    [string, Record<string, { operationId: string }>]
  >)
    for (const [method, op] of Object.entries(item))
      if (path.startsWith("/api/v1/") && !/^(edge|api)\./.test(op.operationId))
        ops.push([op.operationId, method, path]);
  assert.ok(ops.length > 200);
  for (const [name, method, path] of ops) {
    const r = (routes as Record<string, { method: string; path: string }>)[name as string];
    assert.ok(r, `${name} missing`);
    assert.equal(r.method, (method as string).toUpperCase());
    assert.equal(r.path, path);
  }
  assert.equal(Object.keys(routes).length, ops.length);
});

test("schema shapes: nullable, enums, refs, optional fields", () => {
  const text = generate(
    JSON.stringify({
      openapi: "3.0.0",
      paths: {
        "/api/v1/things/{id}": {
          get: {
            operationId: "things.get",
            summary: "Get a thing",
            parameters: [
              { name: "id", in: "path", required: true, schema: { type: "string" } },
              { name: "tags", in: "query", schema: { type: "array", items: { type: "string" } } },
            ],
            responses: {
              "200": {
                content: { "application/json": { schema: { $ref: "#/components/schemas/Thing" } } },
              },
            },
          },
        },
      },
      components: {
        schemas: {
          Thing: {
            type: "object",
            required: ["id"],
            properties: {
              id: { type: "string", description: "the id */ escaped" },
              kind: { type: "string", enum: ["a", "b"], nullable: true },
              n: { type: "integer" },
              any: { oneOf: [{ type: "string" }, { type: "array", items: { type: "number" } }] },
              meta: { type: "object", additionalProperties: { type: "boolean" } },
            },
          },
        },
      },
    }),
  );
  assert.match(text, /id: string;/);
  assert.match(text, /kind\?: "a" \| "b" \| null;/);
  assert.match(text, /n\?: number;/);
  assert.match(text, /any\?: string \| Array<number>;/);
  assert.match(text, /meta\?: \{ \[key: string\]: boolean \};/);
  assert.match(text, /\*\\\/ escaped/);
  assert.match(text, /output: Schemas\["Thing"\];/);
  assert.match(text, /"query":\{"tags":"json"\}/);
});

test("query option builders and invalidation predicates", async () => {
  const api = createMockClient({
    "flags.list": (i) => ({ flags: [], next: i.after ? null : "n1" }) as never,
  });
  const q = opQuery(api, "flags.list", { env_id: "e" });
  assert.deepEqual(q.queryKey, ["flags.list", { env_id: "e" }]);
  assert.deepEqual(await q.queryFn({}), { flags: [], next: "n1" });

  const inf = opInfiniteQuery(api, "flags.list", { env_id: "e" });
  const first = await inf.queryFn({});
  assert.equal(inf.getNextPageParam(first), "n1");
  assert.equal(inf.getNextPageParam(await inf.queryFn({ pageParam: "n1" })), undefined);

  const p = invalidates("flags.update", { env_id: "e1", key: "k" });
  assert.equal(p({ queryKey: ["flags.list", { env_id: "e1" }] }), true);
  assert.equal(p({ queryKey: ["flags.list", { env_id: "e2" }] }), false);
  assert.equal(p({ queryKey: ["flags.get", { project_id: "p" }] }), true);
  assert.equal(p({ queryKey: ["cohorts.list", { env_id: "e1" }] }), false);

  const k = invalidatesKinds(["flags"], "e1");
  assert.equal(k({ queryKey: ["flags.get", { env_id: "e1" }] }), true);
  assert.equal(k({ queryKey: ["flags.get", { env_id: "e9" }] }), false);
  assert.equal(k({ queryKey: ["scripts.list", { env_id: "e1" }] }), false);
});
