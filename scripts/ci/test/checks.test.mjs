import assert from "node:assert/strict";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { checkDialect } from "../analytics-dialect.mjs";
import { checkRowPolicy, checkViews } from "../ch-row-policy.mjs";
import { checkErrors } from "../error-fixes.mjs";
import { checkHooks } from "../hooks-dts.mjs";
import { checkRegistry } from "../plan-registry.mjs";
import { checkTypes } from "../plan-types.mjs";

const fx = (p) => fileURLToPath(new URL(`./fixtures/${p}`, import.meta.url));
const repo = fileURLToPath(new URL("../../../", import.meta.url));

test("plan-types fails on a broken ts block, with its doc:line", () => {
  const errs = checkTypes(fx("bad-snippet"), `${repo}packages/script-types/index.d.ts`);
  assert.ok(
    errs.some((e) => e.startsWith("docs/plan/broken.md:4: ") && e.includes("nope")),
    errs.join("\n"),
  );
});

test("plan-registry fails on unregistered prefix, env var and permission", () => {
  const errs = checkRegistry(fx("bad-registry")).join("\n");
  for (const s of ["`zzz_`", "KET_NOT_REGISTERED", "`bogus`"]) assert.ok(errs.includes(s), errs);
});

test("error-fixes fails on a code without cause and fix, a dead page, doc or setting, and an unregistered code", async () => {
  const errs = (await checkErrors(fx("bad-errors"))).join("\n");
  for (const s of [
    "no_fix: no cause",
    "no_fix: no fix",
    "bad_links: the dashboard has no page /nope",
    "bad_links: KET_NOPE is not a registered variable",
    "bad_links: docs/hosting/a.md has no heading #gone",
    "server/lib/a.ex:2: :unregistered",
  ])
    assert.ok(errs.includes(s), `${s}\n${errs}`);
  assert.ok(!errs.includes("fine"), errs);
});

test("ch-row-policy fails on missing headers", () => {
  const errs = checkRowPolicy(fx("bad-ch"), fx("bad-ch/migrations")).join("\n");
  assert.match(errs, /ket\.a: missing "-- ket:dsr/);
  assert.match(errs, /ket\.b: missing "-- ket:sql_exposed/);
});

test("ch-row-policy accepts a compliant migration", () => {
  assert.deepEqual(checkRowPolicy(fx("good-ch"), fx("good-ch/migrations")), []);
});

test("ch-row-policy fails on a view missing the literal env filter", () => {
  const errs = checkViews(fx("bad-ch"), [fx("bad-ch/views")]).join("\n");
  assert.match(errs, /view ket_sql_\{env_hex\}\.v: reads 2 base table\(s\) but has 1/);
});

test("ch-row-policy ignores a literal env filter inside a block comment", () => {
  const errs = checkViews(fx("bad-ch"), [fx("bad-ch/views_block")]).join("\n");
  assert.match(errs, /reads 1 base table\(s\) but has 0/);
});

test("ch-row-policy accepts filtered views, and the real repo's view templates", () => {
  assert.deepEqual(checkViews(fx("good-ch"), [fx("good-ch/views")]), []);
  assert.deepEqual(checkViews(repo), []);
});

test("hooks-dts: index.d.ts and hooks.json declare the same hooks", () => {
  assert.deepEqual(checkHooks(repo), []);
});

test("hooks-dts fails on a hook missing from hooks.json", () => {
  const errs = checkHooks(fx("bad-hooks")).join("\n");
  assert.match(errs, /index\.d\.ts declares hook crash\.report, missing from hooks\.json/);
  assert.match(errs, /hooks\.json family crash\.gone \(crash\.gone\) not in index\.d\.ts/);
  assert.match(errs, /crash\.issueCreated: ctx_schema Nope, index\.d\.ts has CrashContext/);
});

test("analytics-dialect flags ClickHouse-only literals outside lib/ket/analytics, not docs or interpolations", () => {
  const root = fx("bad-dialect");
  const errs = checkDialect(root, `${root}/no-baseline.txt`);
  assert.equal(errs.length, 1, errs.join("\n"));
  assert.match(errs[0], /server\/lib\/ket\/foo\.ex: 3 ClickHouse-only token\(s\)/);
  assert.match(errs[0], /7 FINAL, 9 argMax\/argMin, 12 SETTINGS/);
});

test("analytics-dialect: the repo matches its baseline", () => {
  assert.deepEqual(checkDialect(repo), []);
});
