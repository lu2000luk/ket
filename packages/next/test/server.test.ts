// @vitest-environment node
// The server helpers against fake requests and a fake fetch: no Next server. They take Web Requests,
// so a `new Request(...)` stands in for a NextRequest (node: happy-dom's Request drops `cookie`).
import { afterEach, describe, expect, test } from "vitest";
import {
  ANON_COOKIE,
  evaluateFlags,
  getBootstrap,
  ketOnRequestError,
  ketRequestHeaders,
  withKet,
  withKetCookie,
} from "../src/index.ts";
import { crashOf, fetchMock, sent, server, shutdownAll } from "./fixtures.ts";

afterEach(shutdownAll);

describe("server helpers", () => {
  test("getBootstrap reads the anonymous id cookie and the user", async () => {
    fetchMock();
    const k = server();
    const cookies = { get: (n: string) => (n === ANON_COOKIE ? { value: "anon_c" } : undefined) };
    const boot = await getBootstrap(k, { cookies, user: { appId: "u_1", props: { plan: "pro" } } });
    expect(boot).toMatchObject({
      version: 4,
      anonymousId: "anon_c",
      appUserId: "u_1",
      flags: { theme: { value: "B", variant: "b" } },
    });
    expect(sent.filter((s) => s.path.startsWith("/f/"))).toEqual([]); // local rules
  });

  test("evaluateFlags: a first visit gets an anonymous id cookie, forwarded to the render", async () => {
    fetchMock();
    const k = server();
    const r1 = await evaluateFlags(k, new Request("https://app.test/"), {
      keys: ["theme", "nope"],
    });
    expect(r1.anonymousId).toMatch(/^anon_[0-9a-f]{32}$/);
    expect(r1.flags.theme).toMatchObject({ value: "B", variant: "b" });
    expect(r1.flags.nope.errorCode).toBe("FLAG_NOT_FOUND");
    expect(r1.setCookie).toBe(
      `${ANON_COOKIE}=${r1.anonymousId}; Path=/; Max-Age=31536000; SameSite=Lax; Secure`,
    );
    const res = withKetCookie(new Response(null), r1);
    expect(res.headers.get("set-cookie")).toBe(r1.setCookie);
    const req = new Request("https://app.test/", { headers: { cookie: "a=1" } });
    expect(ketRequestHeaders(req, r1).get("cookie")).toBe(`a=1; ${ANON_COOKIE}=${r1.anonymousId}`);

    const again = new Request("https://app.test/x", {
      headers: { cookie: `${ANON_COOKIE}=${r1.anonymousId}` },
    });
    const r2 = await evaluateFlags(k, again, { keys: ["theme"], user: () => ({ appId: "u_2" }) });
    expect(r2.anonymousId).toBe(r1.anonymousId);
    expect(r2.setCookie).toBeNull();
    expect(r2.context.user).toEqual({ appId: "u_2", anonymousId: r1.anonymousId });
  });

  test("evaluateFlags: a malformed anonymous id cookie is replaced, not thrown on", async () => {
    fetchMock();
    const k = server();
    const req = new Request("https://app.test/", { headers: { cookie: `${ANON_COOKIE}=%E0` } });
    const r = await evaluateFlags(k, req, { keys: ["theme"] });
    expect(r.anonymousId).toMatch(/^anon_[0-9a-f]{32}$/);
    expect(r.setCookie).toContain(r.anonymousId);
  });

  test("withKet: scope from the request, flush before returning, errors captured and rethrown", async () => {
    fetchMock();
    const k = server();
    const h = withKet(k, async (req: Request) => {
      k.capture({ event: "api_hit", userId: "u" });
      if (new URL(req.url).pathname === "/boom") throw new Error("route failed");
      return Response.json({ ok: true });
    });
    const ok = await h(new Request("https://app.test/ok", { headers: { "user-agent": "UA" } }));
    expect(await ok.json()).toEqual({ ok: true });
    expect(sent.filter((s) => s.path === "/i/v1/batch")).toHaveLength(1);
    await expect(h(new Request("https://app.test/boom?x=1", { method: "POST" }))).rejects.toThrow(
      "route failed",
    );
    const env = sent.filter((s) => s.path === "/i/v1/envelope");
    expect(env).toHaveLength(1);
    const c = crashOf(env[0]);
    expect(c).toMatchObject({
      handled: false,
      request: { method: "POST", url: "https://app.test/boom" },
    });
    expect(c.exception[0].mechanism.type).toBe("next.route_handler");

    const waits: Promise<unknown>[] = [];
    const later = withKet(k, async () => new Response("x"), {
      waitUntil: (p) => void waits.push(p),
    });
    await later(new Request("https://app.test/later"));
    expect(waits).toHaveLength(1);
  });

  test("ketOnRequestError: a crash with the route as tags", async () => {
    fetchMock();
    const k = server();
    await ketOnRequestError(k)(
      new Error("rsc failed"),
      { path: "/shop?q=1", method: "GET", headers: { "user-agent": "UA/3" } },
      { routerKind: "App Router", routePath: "/shop", routeType: "render" },
    );
    const c = crashOf(sent.filter((s) => s.path === "/i/v1/envelope")[0]);
    expect(c).toMatchObject({
      tags: {
        "next.routerKind": "App Router",
        "next.routePath": "/shop",
        "next.routeType": "render",
      },
      request: { method: "GET", url: "/shop", headers: { "user-agent": "UA/3" } },
    });
    expect(c.exception[0].mechanism.type).toBe("next.on_request_error");
  });
});
