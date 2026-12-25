import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { anchors, checkDocs, docFiles } from "../check-docs.mjs";
import { checkSnippets } from "../check-snippets.mjs";
import { cell, generate as krmPages } from "../gen-krm-ref.mjs";
import { anchor, apiData, generate, model } from "../gen-script-ref.mjs";
import { unplan } from "../unplan.mjs";

const fx = fileURLToPath(new URL("./fixtures/", import.meta.url));
const repo = fileURLToPath(new URL("../../../", import.meta.url));

test("GitHub heading anchors", () => {
  assert.equal(anchor("Setup `flags_list`"), "setup-flags_list");
  assert.equal(anchor("JSON & helpers"), "json--helpers");
  assert.ok(anchors(`${fx}docs/guides/b.md`).has("second-part-1"));
  assert.ok(anchors(`${fx}docs/guides/b.md`).has("custom"));
});

test("check-docs: broken links, missing anchors and bare fences fail; docs/plan is skipped", () => {
  const files = docFiles(fx);
  assert.ok(files.every((f) => !f.replaceAll("\\", "/").includes("/plan/")));
  const errs = checkDocs(fx, files).join("\n");
  assert.match(errs, /a\.md:8: nope\.md: no such file/);
  assert.match(errs, /a\.md:8: b\.md#nope: no such anchor/);
  assert.match(errs, /a\.md:10: fenced block without a language/);
  assert.equal(checkDocs(fx, files).length, 3, errs);
});

test("check-snippets: script, SDK and UI Kit TSX blocks are type-checked; nocheck counts against the budget", () => {
  const errs = checkSnippets(repo, [`${fx}docs/guides/a.md`]);
  const text = errs.join("\n");
  assert.match(text, /a\.md:15: TS2322/); // script block, against @ket/script-types
  assert.ok(!/a\.md:16:/.test(text), text); // events.trigger exists
  assert.match(text, /a\.md:21: TS2554/); // init(42) against @ket/js: the options are required
  assert.match(text, /a\.md:27: TS2339 .*nope/); // SurveyUiProps.step is a number
  assert.ok(!text.includes("class"), text); // Preact's class attribute is fine
  assert.match(text, /1 of 4 ts\/tsx blocks are nocheck/);
});

test("gen-script-ref: sections, overloads, globals; the committed pages are current", () => {
  const m = model(`export {};
declare global {
  namespace Ket {
    // ───────── Flags (05 §4) ─────────
    /** A flag. */
    interface Flag { key: string }
    function f(a: string): void;
    function f(a: number): void;
  }
  /** Flag API. */
  const flags: Ket.Flag;
}`);
  assert.deepEqual(
    m.sections.map((s) => [s.slug, s.title, s.decls.map((d) => d.name)]),
    [["flags", "Flags", ["Flag", "f"]]],
  );
  assert.equal(m.sections[0].decls[0].doc, "A flag.");
  assert.equal(m.sections[0].decls[1].code.split("\n").length, 2);
  assert.deepEqual(
    m.globals.map((g) => g.name),
    ["flags"],
  );
  assert.deepEqual(generate(repo), []);
});

test("gen-script-ref: script-api.json globals, members, kinds, docs and examples", () => {
  const d = apiData(
    `export {};
declare global {
  namespace Ket {
    // ───────── Utils ─────────
    interface Utils {
      now(): number; // coarse
      /** Hash it. */
      hash(s: string): string;
      get ended(): HookPoint<X>; set ended(h: HookSlot<X>);
      app: { db(n: string): unknown };
    }
  }
  const utils: Ket.Utils;
}`,
    [{ file: "docs/a.md", text: 'const h = utils.hash("x");\nlog(h);' }],
  );
  const [g] = d.globals;
  assert.equal(g.name, "utils");
  assert.equal(g.page, "utils.md#utils");
  assert.deepEqual(
    g.members.map((m) => [m.name, m.kind, m.doc]),
    [
      ["now", "method", "coarse"],
      ["hash", "method", "Hash it."],
      ["ended", "hook", ""],
      ["app", "property", ""],
    ],
  );
  assert.deepEqual(g.members[1].examples, [
    { source: "docs/a.md", code: 'const h = utils.hash("x");\nlog(h);' },
  ]);
  assert.deepEqual(g.members[0].examples, []);
});

test("unplan drops plan citations and keeps the rest", () => {
  assert.equal(
    unplan(
      "/** 22 §10.5: linear (R-35; planned, #318). */\nx: 1; // 04 §15.3\ny; // (KEX, 05 §3) RFC 6749 §5.2\n",
    ),
    "/** linear (planned). */\nx: 1;\ny; // (KEX) RFC 6749 §5.2\n",
  );
  assert.equal(unplan("a (02 §9.6, §10.9; 05 §8.6) (OD-61, b) (c, OD-69: d)"), "a (b) (c: d)");
});

test("gen-krm-ref: cells drop plan references and escape; every config key and metric is on its page", () => {
  assert.equal(
    cell("Storage (26 §7.3) (kept, 26 §12.2) `<a>` | <b>"),
    "Storage (kept) `<a>` \\| &lt;b>",
  );
  const pages = krmPages(repo);
  const [config, metrics] = Object.values(pages);
  assert.ok(!config.includes("§") && !config.includes("[object"));
  const schema = JSON.parse(readFileSync(`${repo}packages/krm/config.schema.json`, "utf8"));
  for (const key of Object.keys(schema.properties)) assert.ok(config.includes(`\`${key}`), key);
  const catalog = JSON.parse(readFileSync(`${repo}packages/krm/catalog.json`, "utf8"));
  for (const m of catalog.metrics) assert.ok(metrics.includes(`| \`${m.name}\` |`), m.name);
  for (const [path, text] of Object.entries(pages))
    assert.equal(readFileSync(`${repo}${path}`, "utf8").replaceAll("\r\n", "\n"), text, path);
});
