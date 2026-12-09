// 22 §20 (#431): annotations from a server key, against a fake fetch.
import { afterEach, expect, test, vi } from "vitest";
import { init } from "../src/node.ts";

afterEach(() => vi.unstubAllGlobals());

test("create posts to the key's project and list reads one page", async () => {
  const calls: { url: string; init: RequestInit }[] = [];
  const row = {
    id: "ann_1",
    text: "Deployed",
    starts_at: "2026-12-01T10:00:00.000Z",
    tags: ["ci"],
  };
  vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
    calls.push({ url, init });
    const body = init.method === "POST" ? row : { annotations: [row], next: null };
    return new Response(JSON.stringify(body), { status: init.method === "POST" ? 201 : 200 });
  });
  const k = init("ket_sk_test", { host: "https://ket.test/", flags: false, crashes: false });

  expect(
    await k.annotations.create({ text: "Deployed", at: Date.UTC(2026, 11, 1, 10), tags: ["ci"] }),
  ).toEqual(row);
  expect(calls[0].url).toBe("https://ket.test/api/v1/projects/current/annotations");
  expect((calls[0].init.headers as Record<string, string>).authorization).toBe(
    "Bearer ket_sk_test",
  );
  expect(JSON.parse(calls[0].init.body as string)).toEqual({
    text: "Deployed",
    starts_at: "2026-12-01T10:00:00.000Z",
    tags: ["ci"],
  });

  expect(await k.annotations.list({ tags: ["a,b"], env: "production" })).toEqual([row]);
  const u = new URL(calls[1].url);
  expect(u.pathname).toBe("/api/v1/projects/current/annotations");
  expect(u.searchParams.get("env_id")).toBe("production");
  expect(JSON.parse(u.searchParams.get("tags") ?? "")).toEqual(["a,b"]);
  await k.shutdown(0);
});

test("an error response rejects with its detail", async () => {
  vi.stubGlobal(
    "fetch",
    async () => new Response(JSON.stringify({ detail: "missing insights:write" }), { status: 403 }),
  );
  const k = init("ket_sk_test", { host: "https://ket.test", flags: false, crashes: false });
  await expect(k.annotations.create({ text: "x" })).rejects.toThrow("403 missing insights:write");
  await k.shutdown(0);
});
