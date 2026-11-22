import assert from "node:assert/strict";
import { test } from "node:test";
import { expect, matches } from "../src/expect.ts";

test("matchers pass and fail", async () => {
  expect(1).toBe(1);
  expect({ a: [1, { b: 2 }] }).toEqual({ a: [1, { b: 2 }] });
  expect([{ t: "x", v: 5 }]).toContainEqual({ t: "x", v: 5 });
  expect("hello world").toContain("world");
  expect({ a: 1, b: { c: 2, d: 3 } }).toMatchObject({ b: { c: 2 } });
  expect([1, 2]).toHaveLength(2);
  expect(3).toBeGreaterThan(2);
  expect(undefined).toBeUndefined();
  expect(1).not.toBe(2);
  expect(() => {
    throw new Error("boom");
  }).toThrow("boom");
  await expect(Promise.reject(new Error("nope"))).rejects.toThrow(/no/);
  assert.throws(() => expect(1).toBe(2), /expected 1 to be 2/);
  assert.throws(() => expect([1]).not.toContainEqual(1), /not to contain/);
  assert.equal(matches({ a: "xyz" }, { a: /y/ }), true);
  assert.equal(matches([1, 2], [1]), false);
});
