import assert from "node:assert/strict";
import { test } from "node:test";
import { isKetApiError } from "../src/index.ts";
import { createMockClient, mockError, sseEvent } from "../src/mock.ts";

test("handlers get the decoded input; calls are recorded", async () => {
  const api = createMockClient({
    "flags.get": (input) => ({ key: input.key, env_id: input.env_id, enabled: true }),
    "flags.list": { flags: [], next: null },
  });
  assert.deepEqual(await api.op("flags.get", { env_id: "env 1", key: "a.b" }), {
    key: "a.b",
    env_id: "env 1",
    enabled: true,
  });
  await api.op("flags.list", { env_id: "e", archived: true, limit: 5 });
  assert.deepEqual(
    api.mock.calls.map((c) => c.name),
    ["flags.get", "flags.list"],
  );
  // query values come back with their types
  assert.deepEqual(api.mock.callsOf("flags.list")[0]?.input, {
    env_id: "e",
    archived: true,
    limit: 5,
  });
  assert.ok(api.mock.calls[0]?.requestId);
  api.mock.reset();
  assert.equal(api.mock.calls.length, 0);
});

test("bodies, arrays in queries and literal routes resolve like the server router", async () => {
  const api = createMockClient({
    "flags.update": (input) => ({ ...input }) as never,
    "events.volume": (input) => ({ got: input.event }) as never,
    "cohorts.create_from_insight": () => ({ id: "coh_1" }) as never,
  });
  assert.deepEqual(
    await api.op("flags.update", { env_id: "e", key: "k", track_exposures: false }),
    {
      env_id: "e",
      key: "k",
      track_exposures: false,
    },
  );
  assert.deepEqual(await api.op("events.volume", { env_id: "e", event: ["a", "b"] }), {
    got: ["a", "b"],
  });
  // `cohorts/from_insight` is a literal segment, not a cohort id
  assert.deepEqual(await api.op("cohorts.create_from_insight", { env_id: "e" } as never), {
    id: "coh_1",
  });
});

test("every Op's own path resolves to that Op (literal segments win over params in any route order)", async () => {
  const api = createMockClient({
    "request_trace_settings.get_instance": () => ({ scope: "instance" }) as never,
  });
  // `/admin/request-traces/settings` beside `/admin/request-traces/{id}`
  assert.deepEqual(await api.op("request_trace_settings.get_instance", { org_id: "o" } as never), {
    scope: "instance",
  });
});

test("mockError answers a problem the client maps back; missing handlers are 501", async () => {
  const api = createMockClient({
    "flags.get": () => {
      throw mockError("forbidden", "missing permission flags:read", {
        details: { permission: "flags:read" },
      });
    },
  });
  const e = await api.op("flags.get", { env_id: "e", key: "k" }).catch((x) => x);
  assert.ok(isKetApiError(e, "forbidden"));
  assert.equal(e.status, 403);
  assert.deepEqual(e.details, { permission: "flags:read" });
  assert.ok(e.requestId);

  const m = await api.op("flags.list", { env_id: "e" }).catch((x) => x);
  assert.ok(isKetApiError(m, "not_implemented"));
  assert.equal(m.status, 501);
});

test("on() adds handlers; batch runs each and keeps failures in place", async () => {
  const api = createMockClient();
  api.mock.on("flags.get", (input) => ({ key: input.key }) as never);
  const [a, b, c] = await api.batch([
    { name: "flags.get", input: { env_id: "e", key: "x" } },
    { name: "flags.list", input: { env_id: "e" } },
    { name: "flags.get", input: { env_id: "e", key: "y" } },
  ]);
  assert.ok(a.ok && a.output.key === "x");
  assert.ok(!b.ok && b.error.code === "not_implemented");
  assert.ok(c.ok && c.output.key === "y");
  assert.equal(api.mock.callsOf("flags.get").length, 2);
});

test("stream handlers answer SSE frames; a throw ends the stream with an error event", async () => {
  const api = createMockClient({
    "events.tail": async function* () {
      yield sseEvent("rows", { rows: [], dropped: 0, sampled_out: 0, seq: 0 }, "1");
      yield { rows: [], dropped: 0, sampled_out: 0, seq: 1 };
      throw mockError("forbidden", "revoked");
    },
  });
  const got: unknown[] = [];
  await assert.rejects(
    async () => {
      for await (const e of api.stream("events.tail", { env_id: "e" })) got.push([e.event, e.id]);
    },
    (e) => isKetApiError(e, "forbidden"),
  );
  assert.deepEqual(got, [
    ["rows", "1"],
    ["message", "1"],
  ]);
});

test("paging helpers work against the mock", async () => {
  const api = createMockClient({
    "flags.list": (input) =>
      (input.after
        ? { flags: [{ key: "c" }], next: null }
        : { flags: [{ key: "a" }, { key: "b" }], next: "cur" }) as never,
  });
  const keys = (await api.all("flags.list", { env_id: "e" })).map((f) => f.key);
  assert.deepEqual(keys, ["a", "b", "c"]);
});
