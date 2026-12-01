import { describe, expect, it } from "vitest";
import {
  callDur,
  contextFromPath,
  loadRecent,
  parseContext,
  prefill,
  pushRecent,
  toEntry,
} from "./scratchpad";

describe("scratchpad helpers", () => {
  it("reads a context from search params and env paths", () => {
    expect(parseContext({ kind: "flag", id: "new-ui" })).toEqual({ kind: "flag", id: "new-ui" });
    expect(parseContext({ kind: "nope", id: "x" })).toEqual({});
    expect(parseContext({ kind: "user", id: "" })).toEqual({});
    const base = "/acme/app/staging";
    expect(contextFromPath(`${base}/users/usr%201`, base)).toEqual({ kind: "user", id: "usr 1" });
    expect(contextFromPath(`${base}/flags/new-ui/settings`, base)).toEqual({
      kind: "flag",
      id: "new-ui",
    });
    expect(contextFromPath(`${base}/insights/new`, base)).toBeUndefined();
    expect(contextFromPath(`${base}/sql`, base)).toBeUndefined();
    expect(contextFromPath("/elsewhere/users/u", base)).toBeUndefined();
  });

  it("prefills the loader line with the id JSON-quoted", () => {
    expect(prefill({ kind: "crash", id: 'a"b' }).split("\n")[0]).toBe(
      'const x = await utils.scratchpad.crash("a\\"b");',
    );
    // a dataset gets the dataset.preprocess template (04 §15.3)
    expect(parseContext({ kind: "dataset", id: "dst_1" })).toEqual({
      kind: "dataset",
      id: "dst_1",
    });
    const tpl = prefill({ kind: "dataset", id: "dst_1" });
    expect(tpl).toContain('await utils.scratchpad.dataset("dst_1")');
    expect(tpl).toContain("ai.dataset.preprocess = (ctx) => preprocess(ctx.entries)");
  });

  it("keeps the newest 20 recent scratches, deduplicated by source", () => {
    for (let i = 0; i < 25; i++) pushRecent("env_1", { source: `s${i % 22}`, lang: "ts", at: i });
    const list = loadRecent("env_1");
    expect(list).toHaveLength(20);
    expect(list[0]).toMatchObject({ source: "s2", at: 24 });
    expect(new Set(list.map((r) => r.source)).size).toBe(20);
    localStorage.setItem("ket.scratchpad.recent.env_2", "not json");
    expect(loadRecent("env_2")).toEqual([]);
  });

  it("reads a call's duration and drops unknown event kinds", () => {
    const e = toEntry(0, "call", { op: "flags.get", duration_ms: 2, t_us: 5000 }, 0);
    expect(e && callDur(e.data)).toBe(2000);
    expect(toEntry(1, "ping", {}, 0)).toBeNull();
  });
});
