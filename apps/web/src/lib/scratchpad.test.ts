import { describe, expect, it } from "vitest";
import {
  callSpans,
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

  it("turns call events into waterfall spans", () => {
    const e = toEntry(0, "call", { op: "flags.get", duration_ms: 2, t_us: 5000 }, 0);
    expect(toEntry(1, "ping", {}, 0)).toBeNull();
    expect(callSpans(e ? [e] : [])).toEqual([
      { op: "flags.get", start_offset_us: 3000, dur_us: 2000, status: "ok" },
    ]);
  });
});
