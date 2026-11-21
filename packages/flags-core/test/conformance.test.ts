// packages/flag-vectors conformance (05 §3.8): the same files the Elixir evaluator passes.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import {
  bucket,
  evalCondition,
  evaluateAllFlags,
  evaluateFlag,
  type FlagEvalOptions,
  type FlagPayload,
  type Kir,
  load,
  loadFlags,
  murmur3,
  type Payload,
  validate,
} from "../src/index.ts";

const read = (file: string) =>
  JSON.parse(readFileSync(new URL(`../../flag-vectors/${file}`, import.meta.url), "utf8"));

interface Case {
  name: string;
  kir: Kir;
  payload?: Payload;
  context: string;
  unit?: string;
  expect: boolean | "error";
}

test("hash.json", () => {
  const v = read("hash.json");
  for (const c of v.murmur3) assert.equal(murmur3(c.input), c.h, c.input);
  for (const c of v.bucket) {
    assert.equal(murmur3(c.input), c.h, c.input);
    assert.equal(bucket(c.salt, c.purpose, c.unit), c.bucket, c.input);
  }
});

test("kex.json cases", () => {
  const v = read("kex.json");
  const cases: Case[] = v.cases;
  assert.ok(cases.length > 100);
  for (const c of cases) {
    // a payload or tree the loader refuses is "error", like on the server
    const l = load(c.payload);
    const r =
      l.ok && validate(c.kir, l.loaded) === null
        ? evalCondition(c.kir, v.contexts[c.context], l.loaded, { now: v.now, unit: c.unit })
        : { ok: false as const, error: "rejected at load" };
    assert.equal(r.ok ? r.value : "error", c.expect, `${c.name}: ${JSON.stringify(r)}`);
  }
});

test("kex.json rejects: malformed trees fail at load, even where never evaluated", () => {
  const rejects: { name: string; kir: Kir; payload?: Payload }[] = read("kex.json").rejects;
  assert.ok(rejects.length > 10);
  for (const c of rejects) {
    const l = load(c.payload);
    assert.ok(!l.ok || validate(c.kir, l.loaded) !== null, c.name);
  }
});

test("load never throws on malformed payloads", () => {
  for (const bad of [
    null,
    1,
    "x",
    [],
    { regex: 1 },
    { sets: { a: 1 } },
    { segments: "s" },
    { regex: { a: 1 } },
  ])
    assert.doesNotThrow(() => load(bad as never), JSON.stringify(bad));
  assert.equal(load({ regex: [] } as never).ok, false);
});

test("server-only nodes fail instead of guessing", () => {
  const r = evalCondition(["==", ["srv", "geo", "country"], "IT"], { geo: { country: "IT" } });
  assert.deepEqual(r, { ok: false, error: "unknown opcode srv" });
});

test("prototype keys are not context values", () => {
  assert.deepEqual(evalCondition(["has", "user.constructor"], { user: {} }), {
    ok: true,
    value: false,
  });
});

test("cyclic segments hit the depth limit", () => {
  const l = load({ segments: { c1: ["seg", "c1"] } });
  assert.ok(l.ok);
  assert.notEqual(validate(["seg", "c1"], l.loaded), null);
  assert.equal(evalCondition(["seg", "c1"], {}, l.loaded).ok, false);
});

interface FlagCase {
  name: string;
  payload: string;
  flag: string;
  context: string;
  type?: FlagEvalOptions["type"];
  default?: unknown;
  expect: Record<string, unknown>;
}

// fields always compared (absent = null); any other field in `expect` is compared too
const FIELDS = [
  "value",
  "variant",
  "reason",
  "reasonDetail",
  "ruleId",
  "errorCode",
  "experimentId",
];

test("flags.json cases (serverCases are Ket only)", () => {
  const v = read("flags.json");
  const cases: FlagCase[] = v.cases;
  assert.ok(cases.length > 50);
  const loaded = loadFlags(v.payloads.sdk as FlagPayload);
  for (const c of cases) {
    const opts: FlagEvalOptions = { now: v.now, type: c.type };
    if ("default" in c) opts.default = c.default;
    const r = evaluateFlag(loaded, c.flag, v.contexts[c.context], opts) as unknown as Record<
      string,
      unknown
    >;
    for (const k of new Set([...FIELDS, ...Object.keys(c.expect)]))
      assert.deepEqual(
        r[k] ?? null,
        c.expect[k] ?? null,
        `${c.name}: ${k} in ${JSON.stringify(r)}`,
      );
  }
});

test("evaluateAllFlags agrees with evaluateFlag", () => {
  const v = read("flags.json");
  const loaded = loadFlags(v.payloads.sdk as FlagPayload);
  for (const ctx of Object.values(v.contexts) as Record<string, unknown>[]) {
    const all = evaluateAllFlags(loaded, ctx, { now: v.now });
    for (const [k, r] of Object.entries(all))
      assert.deepEqual(r, evaluateFlag(loaded, k, ctx, { now: v.now }), k);
  }
});
