// packages/flag-vectors conformance (05 §3.8): the same files the Elixir evaluator passes.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { bucket, evalCondition, type Kir, load, murmur3, type Payload } from "../src/index.ts";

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
    const r = evalCondition(c.kir, v.contexts[c.context], load(c.payload), {
      now: v.now,
      unit: c.unit,
    });
    assert.equal(r.ok ? r.value : "error", c.expect, `${c.name}: ${JSON.stringify(r)}`);
  }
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
  const loaded = load({ segments: { c1: ["seg", "c1"] } });
  assert.equal(evalCondition(["seg", "c1"], {}, loaded).ok, false);
});
