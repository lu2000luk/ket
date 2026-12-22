import { describe, expect, it, vi } from "vitest";
import { fieldErrors } from "@/lib/errors";
import { ApiError, createApi, opPathParams } from "./client";

function fakeFetch(status = 200, body: unknown = {}) {
  return vi.fn(
    async (_url: string | URL | Request, _init?: RequestInit) =>
      new Response(status === 204 ? null : JSON.stringify(body), {
        status,
        headers: { "content-type": `application/${status < 400 ? "json" : "problem+json"}` },
      }),
  );
}

describe("createApi", () => {
  it("puts path params in the path and the rest in the query for GET", async () => {
    const f = fakeFetch(200, { flags: [] });
    const api = createApi({ fetch: f });
    await api.op("flags.list", { env_id: "env_1", limit: 5, archived: undefined });
    expect(f.mock.calls[0][0]).toBe("/api/v1/environments/env_1/flags?limit=5");
    expect(f.mock.calls[0][1]?.method).toBe("GET");
  });

  it("sends the rest as JSON for writes, with the CSRF header once known", async () => {
    const f = fakeFetch(200, { key: "k" });
    const api = createApi({ fetch: f });
    api.setCsrf("tok");
    await api.op("flags.toggle", { env_id: "env_1", key: "new ui", enabled: false });
    const [url, init] = f.mock.calls[0];
    expect(url).toBe("/api/v1/environments/env_1/flags/new%20ui/toggle");
    expect(init?.method).toBe("POST");
    expect(JSON.parse(String(init?.body))).toEqual({ enabled: false });
    expect(new Headers(init?.headers).get("x-ket-csrf")).toBe("tok");
  });

  it("refuses a missing path param without a request", async () => {
    const f = fakeFetch();
    const api = createApi({ fetch: f });
    await expect(api.op("flags.list", {})).rejects.toMatchObject({ code: "invalid_input" });
    expect(f).not.toHaveBeenCalled();
    expect(opPathParams("flags.toggle")).toEqual(["env_id", "key"]);
  });

  it("turns problem documents into ApiError", async () => {
    const api = createApi({
      fetch: fakeFetch(409, { code: "conflict", title: "taken", details: { a: 1 } }),
    });
    const err = await api.request("POST", "/x", {}).catch((e) => e);
    expect(err).toBeInstanceOf(ApiError);
    expect(err).toMatchObject({
      status: 409,
      code: "conflict",
      message: "taken",
      details: { a: 1 },
    });
  });

  it("keeps the failing fields of an invalid input", async () => {
    const problem = {
      code: "invalid_input",
      title: "invalid input for git_refs.list",
      details: { errors: [{ path: "/limit", message: "500 is larger than the maximum 200" }] },
    };
    const api = createApi({
      fetch: async () =>
        new Response(JSON.stringify(problem), {
          status: 422,
          headers: { "content-type": "application/problem+json" },
        }),
    });
    const err = await api.op("git_refs.list", { project_id: "prj_1", limit: 500 }).catch((e) => e);
    expect(err).toMatchObject({
      code: "invalid_input",
      message: "invalid input for git_refs.list",
    });
    expect(fieldErrors(err)).toHaveLength(1);
  });

  it("reports 401 except on the session probes", async () => {
    const onUnauthenticated = vi.fn();
    const api = createApi({
      fetch: fakeFetch(401, { code: "unauthenticated" }),
      onUnauthenticated,
    });
    await api.request("GET", "/me").catch(() => {});
    expect(onUnauthenticated).not.toHaveBeenCalled();
    await api.op("flags.list", { env_id: "e" }).catch(() => {});
    expect(onUnauthenticated).toHaveBeenCalledTimes(1);
  });

  it("a wrong current password (401 invalid_credentials) does not sign out", async () => {
    const onUnauthenticated = vi.fn();
    const api = createApi({
      fetch: fakeFetch(401, { code: "invalid_credentials" }),
      onUnauthenticated,
    });
    await expect(api.request("POST", "/me/password", {})).rejects.toMatchObject({
      code: "invalid_credentials",
    });
    expect(onUnauthenticated).not.toHaveBeenCalled();
  });

  it("retries once after re-auth on reauth_required", async () => {
    const f = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ code: "reauth_required" }), {
          status: 403,
          headers: { "content-type": "application/problem+json" },
        }),
      )
      .mockResolvedValueOnce(new Response(JSON.stringify({ ok: true }), { status: 200 }));
    const api = createApi({ fetch: f, onReauthRequired: async () => true });
    await expect(api.request("POST", "/x", {})).resolves.toEqual({ ok: true });
    expect(f).toHaveBeenCalledTimes(2);
  });

  it("answers undefined for 204", async () => {
    const api = createApi({ fetch: fakeFetch(204) });
    await expect(api.request("DELETE", "/session")).resolves.toBeUndefined();
  });
});

describe("createApi sse", () => {
  it("streams events below /api/v1 and throws an error event as ApiError", async () => {
    const body = [
      'event: log\nid: 1\ndata: {"message":"hi"}\n\n',
      'event: error\nid: 2\ndata: {"code":"script_error","message":"boom"}\n\n',
    ].join("");
    const f = vi.fn(
      async () =>
        new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } }),
    );
    const api = createApi({ fetch: f });
    const seen: unknown[] = [];
    await expect(
      (async () => {
        for await (const e of api.sse("/environments/env_1/scratch_runs/r1/stream")) seen.push(e);
      })(),
    ).rejects.toMatchObject({ code: "script_error", message: "boom" });
    expect(seen).toEqual([{ event: "log", data: { message: "hi" }, id: "1" }]);
    expect(String((f.mock.calls[0] as unknown[])[0])).toBe(
      "/api/v1/environments/env_1/scratch_runs/r1/stream",
    );
  });
});
