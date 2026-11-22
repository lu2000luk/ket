import { describe, expect, test, vi } from "vitest";
import { adv, fake, mk, mockEdge, sse } from "./helpers.ts";

describe("computed.get (02 §11.2)", () => {
  test("global and user values; a missing value is null", async () => {
    const edge = mockEdge((r) => {
      if (r.path === "/c/v1/values/plan_limit")
        return { body: { key: "plan_limit", value: 5, version: 2 } };
      if (r.path === "/c/v1/values/none") return { status: 404 };
      if (r.path === "/c/v1/users/u_1/values")
        return { body: { values: { ltv: { value: 99.5, version: 7 } } } };
      return undefined;
    });
    const ket = mk({ consent: "granted" });
    expect(await ket.computed.get("plan_limit")).toBe(5);
    expect(await ket.computed.get("none")).toBeNull();
    // No app user yet: nothing to read for.
    expect(await ket.computed.get("ltv", { user: true })).toBeNull();
    ket.identify("u_1", undefined, undefined, { userToken: "t.o.k" });
    expect(await ket.computed.get("ltv", { user: true })).toBe(99.5);
    const r = edge.reqs.find((x) => x.path === "/c/v1/users/u_1/values");
    expect(r?.url).toContain("keys=ltv");
    expect(r?.headers["ket-user-token"]).toBe("t.o.k");
    expect(r?.headers.authorization).toMatch(/^Bearer ket_pk_/);
  });

  test("an error answer rejects", async () => {
    mockEdge((r) => (r.path.startsWith("/c/v1/") ? { status: 500 } : undefined));
    const ket = mk({ consent: "granted" });
    await expect(ket.computed.get("x")).rejects.toThrow(/500/);
  });
});

describe("computed.subscribe (02 §11.3)", () => {
  test("SSE: current values, then changes, once per version; unsubscribe closes the stream", async () => {
    const s = sse();
    const edge = mockEdge((r) => (r.path === "/c/v1/stream" ? s.res : undefined));
    const ket = mk({ consent: "granted" });
    const got: [string, unknown, number][] = [];
    const off = ket.computed.subscribe(["a", "b"], (k, v, ver) => got.push([k, v, ver]));
    await vi.waitFor(() => expect(edge.reqs.some((r) => r.path === "/c/v1/stream")).toBe(true));
    const req = edge.reqs.find((r) => r.path === "/c/v1/stream");
    expect(req?.url).toContain("keys=a,b");
    expect(req?.headers.accept).toBe("text/event-stream");
    s.send("value", { key: "a", user: null, value: 1, version: 3 });
    s.send("value", { key: "b", user: null, value: null, version: null });
    s.send("value", { key: "a", user: null, value: 1, version: 3 }); // a reconnect's replay
    s.send("value", { key: "a", user: null, value: 2, version: 4 }, true);
    await vi.waitFor(() => expect(got).toHaveLength(3));
    expect(got).toEqual([
      ["a", 1, 3],
      ["b", null, 0],
      ["a", 2, 4],
    ]);
    off();
    await vi.waitFor(() => expect(s.cancelled).toBe(true));
  });

  test("no event stream: ETag polling every 60 s over values:batch_get", async () => {
    fake();
    let version = 1;
    const edge = mockEdge((r) => {
      if (r.path === "/c/v1/stream") return { status: 200, body: {} }; // not text/event-stream
      if (r.path === "/c/v1/values:batch_get") {
        if (r.headers["if-none-match"] === `"v${version}"`) return { status: 304 };
        return {
          body: { items: [{ key: "a", user: null, value: version * 10, version }] },
          headers: { etag: `"v${version}"` },
        };
      }
      return undefined;
    });
    const ket = mk({ consent: "granted" });
    const got: unknown[] = [];
    ket.computed.subscribe(["a"], (_k, v) => got.push(v));
    await adv(0);
    await vi.waitFor(() => expect(got).toEqual([10]));
    await adv(60_000);
    expect(
      edge.reqs.filter((r) => r.path === "/c/v1/values:batch_get").at(-1)?.headers["if-none-match"],
    ).toBe('"v1"');
    version = 2;
    await adv(60_000);
    await vi.waitFor(() => expect(got).toEqual([10, 20]));
    const body = JSON.parse(
      edge.reqs.find((r) => r.path === "/c/v1/values:batch_get")?.body as string,
    );
    expect(body).toEqual({ items: [{ key: "a" }] });
  });

  test("stream failures during a slow poll start no second poll loop", async () => {
    fake();
    mockEdge();
    const mocked = globalThis.fetch;
    let polls = 0;
    vi.stubGlobal("fetch", (u: string, i?: RequestInit) => {
      const p = new URL(String(u)).pathname;
      if (p === "/c/v1/stream") return Promise.reject(new Error("down"));
      if (p === "/c/v1/values:batch_get") {
        polls++;
        return new Promise(() => {}); // a poll that never answers
      }
      return mocked(u, i);
    });
    const ket = mk({ consent: "granted" });
    ket.computed.subscribe(["a"], () => {});
    for (let i = 0; i < 10; i++) await adv(30_000);
    expect(polls).toBe(1);
  });

  test("an `error` event ends the stream for good", async () => {
    const s = sse();
    const edge = mockEdge((r) => (r.path === "/c/v1/stream" ? s.res : undefined));
    const ket = mk({ consent: "granted" });
    ket.identify("u_1");
    ket.computed.subscribe(["ltv"], () => {}, { user: true });
    await vi.waitFor(() => expect(edge.reqs.some((r) => r.path === "/c/v1/stream")).toBe(true));
    expect(edge.reqs.find((r) => r.path === "/c/v1/stream")?.url).toContain("user=u_1");
    s.send("error", { code: "token_expired", message: "expired", key: "ltv", user: "u_1" });
    await vi.waitFor(() => expect(s.cancelled).toBe(true));
  });
});
