// The docs recipes that are not owner examples (owner-examples.test.ts runs those), and a guard that every recipe with
// a script block is tested by one of the two files.
import assert from "node:assert/strict";
import { after, beforeEach, describe, test } from "node:test";
import { expect, fixtures, invoke, mockKv, reset, stop } from "../src/index.ts";
import { recipeScript, recipeSlugs } from "./recipe.ts";

const OWNER = [
  "engagement-discount",
  "long-conversations",
  "server-crash-alert",
  "smart-model-pick",
];
const HERE = ["identity-verification"];

beforeEach(() => reset());
after(() => stop());

test("every recipe with a script block is tested", () => {
  assert.deepEqual(recipeSlugs(), [...OWNER, ...HERE].sort());
});

describe("identity verification: GET /me/discount", () => {
  const script = recipeScript("identity-verification");
  const hook = "http.route:GET /me/discount";
  const call = (user: Record<string, unknown> | null) =>
    invoke(
      hook,
      fixtures.http("GET", "https://ket.example.com/c/v1/fn/identity/me/discount", {
        user,
        auth: { kind: "pk", keyId: "key_1" },
      }),
      { script },
    );

  test("the token's user reads their discount", async () => {
    await mockKv({ usr_a1: { suggestedDiscount: 15 } });
    const r = await call(fixtures.user({ id: "usr_a1", appId: "a1", verified: true }));
    expect(r.status).toBe("ok");
    // a JSON result becomes a 200 JSON response
    expect(r.result).toEqual({ status: 200, body: { discount: 15 } });
  });

  test("no discount yet → 0", async () => {
    const r = await call(fixtures.user({ id: "usr_b2", appId: "b2", verified: true }));
    expect(r.result).toEqual({ status: 200, body: { discount: 0 } });
  });

  test("no user (a secret-key call) → 400", async () => {
    const r = await call(null);
    expect(r.status).toBe("ok");
    expect(r.result).toMatchObject({ status: 400 });
  });
});
