import { describe, expect, it, vi } from "vitest";
import { chunkMap, emojiStore } from "./emoji-chunks";
import type { EmojiData } from "./picker-model";

const DATA: EmojiData = [
  ["smileys-emotion", [["😀", "grinning face", ""]]],
  ["people-body", [["✋", "raised hand", "", ["✋🏻", "✋🏼", "✋🏽", "✋🏾", "✋🏿"]]]],
];

describe("emoji chunks", () => {
  it("maps base emoji to their group and toned variants to their tone", () => {
    const m = chunkMap(DATA);
    expect(m.get("1f600")).toBe("smileys-emotion");
    expect(m.get("270b")).toBe("people-body");
    expect(m.get("270b-1f3fd")).toBe("tone-3");
  });

  it("loads a chunk once, on demand, and serves its SVGs as data URLs", async () => {
    const load = vi.fn(
      async (chunk: string): Promise<Record<string, string>> =>
        chunk === "smileys-emotion" ? { "1f600": "<svg>😀</svg>" } : {},
    );
    const store = emojiStore(DATA, load);
    const seen = vi.fn();
    store.subscribe(seen);
    expect(store.get("😀")).toBeUndefined();
    expect(load).not.toHaveBeenCalled();
    store.ensure("😀");
    store.ensure("😀");
    expect(load).toHaveBeenCalledTimes(1);
    await vi.waitFor(() => expect(seen).toHaveBeenCalledTimes(1));
    const url = store.get("😀");
    expect(url).toBe(`data:image/svg+xml;charset=utf-8,${encodeURIComponent("<svg>😀</svg>")}`);
    // the same string each time (a stable snapshot for useSyncExternalStore)
    expect(store.get("😀")).toBe(url);
    // only the chunk asked for
    expect(store.get("✋🏽")).toBeUndefined();
    store.ensure("✋🏽");
    expect(load).toHaveBeenLastCalledWith("tone-3");
  });

  it("leaves unknown emoji and failed chunks to the per-file URLs (null)", async () => {
    const store = emojiStore(DATA, () => Promise.reject(new Error("offline")));
    expect(store.get("🦖")).toBeNull();
    store.ensure("😀");
    await vi.waitFor(() => expect(store.get("😀")).toBeNull());
  });
});
