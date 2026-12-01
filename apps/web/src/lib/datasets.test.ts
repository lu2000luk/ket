import { describe, expect, it } from "vitest";
import {
  badJsonlLine,
  changedSpan,
  type DatasetEntry,
  diffCounts,
  diffRows,
  EXAMPLE_LANGS,
  example,
  jobPercent,
  jsonlChunks,
  mappingOf,
  mappingOk,
  nextSlug,
  setUse,
  usesOf,
} from "./datasets";

describe("dataset tools", () => {
  it("maps columns to uses and back; single uses move, input and messages exclude each other", () => {
    const m = { input: "q", messages: null, expected: "a", variables: [], metadata: ["lvl"] };
    const uses = usesOf(["q", "a", "lvl", "x"], m);
    expect(uses).toEqual({ q: "input", a: "expected", lvl: "metadata", x: "ignore" });
    expect(mappingOf(uses)).toEqual(m);
    const moved = setUse(uses, "x", "input");
    expect(moved.q).toBe("ignore");
    expect(setUse(moved, "lvl", "messages")).toMatchObject({ x: "ignore", lvl: "messages" });
    expect(mappingOf(setUse(uses, "x", "variable")).variables).toEqual(["x"]);
    expect(mappingOk(mappingOf({ a: "expected" }))).toBe(false);
    expect(mappingOk(mappingOf({ a: "variable" }))).toBe(true);
  });

  it("pairs the dry run by id: changed, removed, split, unchanged and added", () => {
    const before = [
      { id: "1", input: "a", expected: "x" },
      { id: "2", input: "b" },
      { id: "3", input: "c|d" },
      { id: "4", input: "e" },
    ];
    const after = [
      { id: "1", input: "a", expected: "X" },
      { id: "3", input: "c" },
      { id: "3", input: "d" },
      { id: "4", input: "e" },
      { input: "new" },
    ];
    const rows = diffRows(before, after);
    expect(rows.map((r) => r.kind)).toEqual(["changed", "removed", "split", "same", "added"]);
    expect(diffCounts(rows)).toEqual({ same: 1, changed: 1, removed: 1, split: 1, added: 1 });
    // without ids: unchanged inputs pair with their source, a map pairs by position, a changing filter shows as is
    const kinds = (b: DatasetEntry[], a: DatasetEntry[]) => diffRows(b, a).map((r) => r.kind);
    const abc = [{ input: "a" }, { input: "b" }, { input: "c", expected: "x" }];
    expect(kinds(abc, [{ input: "a" }, { input: "c", expected: "y" }])).toEqual([
      "same",
      "removed",
      "changed",
    ]);
    expect(kinds(abc.slice(0, 2), [{ input: "A" }, { input: "B" }])).toEqual([
      "changed",
      "changed",
    ]);
    expect(kinds(abc.slice(0, 2), [{ input: "A" }])).toEqual(["removed", "removed", "added"]);
  });

  it("chunks JSONL for the 1000-item import and derives copy slugs", () => {
    const text = Array.from({ length: 2500 }, (_, i) => `{"input":"${i}"}`).join("\r\n");
    const chunks = jsonlChunks(`${text}\n\n`);
    expect(chunks.map((c) => c.trim().split("\n").length)).toEqual([1000, 1000, 500]);
    expect(nextSlug("qa")).toBe("qa-v2");
    expect(nextSlug("qa-v2")).toBe("qa-v3");
    expect(nextSlug("qa", ["qa-v2"])).toBe("qa-v3");
  });

  it("finds the changed span and the first bad JSONL line", () => {
    expect(changedSpan("x = 12 apples", "x = 7 apples")).toEqual(["x = ", "12", " apples"]);
    expect(changedSpan("same", "same")).toEqual(["same", "", ""]);
    expect(changedSpan("ab", "abc")).toEqual(["ab", "", ""]);
    expect(badJsonlLine(['{"input":"a"}', "", '{"input":"b"}', ""].join("\n"))).toBeNull();
    expect(badJsonlLine(['{"input":"a"}', "[1]", ""].join("\n"))).toBe(2);
    expect(badJsonlLine(['{"input":"a"}', "", "{oops", ""].join("\r\n"))).toBe(3);
  });

  it("reports job progress and has an example per language naming the files", () => {
    expect(jobPercent({ kind: "hf_import", status: "running", total: 200, done: 50 })).toBe(25);
    expect(jobPercent({ kind: "hf_import", status: "running", total: null })).toBeNull();
    for (const l of EXAMPLE_LANGS) {
      const code = example(l, "qa");
      expect(code).toContain("qa.jsonl");
      expect(code).toContain("qa.out.jsonl");
    }
  });
});
