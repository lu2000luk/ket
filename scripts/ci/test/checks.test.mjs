import assert from "node:assert/strict";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { checkRowPolicy } from "../ch-row-policy.mjs";
import { checkRegistry } from "../plan-registry.mjs";
import { checkTypes } from "../plan-types.mjs";

const fx = (p) => fileURLToPath(new URL(`./fixtures/${p}`, import.meta.url));
const repo = fileURLToPath(new URL("../../../", import.meta.url));

test("plan-types fails on a broken ts block, with its doc:line", () => {
  const errs = checkTypes(fx("bad-snippet"), `${repo}packages/script-types/index.d.ts`);
  assert.ok(
    errs.some((e) => e.startsWith("docs/broken.md:4: ") && e.includes("nope")),
    errs.join("\n"),
  );
});

test("plan-registry fails on unregistered prefix, env var and permission", () => {
  const errs = checkRegistry(fx("bad-registry")).join("\n");
  for (const s of ["`zzz_`", "KET_NOT_REGISTERED", "`bogus`"]) assert.ok(errs.includes(s), errs);
});

test("ch-row-policy fails on missing headers and exposed table without policy", () => {
  const errs = checkRowPolicy(fx("bad-ch"), fx("bad-ch/migrations")).join("\n");
  assert.match(errs, /ket\.a: missing "-- ket:dsr/);
  assert.match(errs, /ket\.a: exposed but no ket_sql_env row policy/);
  assert.match(errs, /ket\.b: missing "-- ket:sql_exposed/);
});

test("ch-row-policy accepts a compliant migration", () => {
  assert.deepEqual(checkRowPolicy(fx("good-ch"), fx("good-ch/migrations")), []);
});
