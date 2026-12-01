import { QueryClient } from "@tanstack/react-query";
import { describe, expect, it } from "vitest";
import { invalidateOp } from "./react";

describe("invalidateOp (08 §2.6)", () => {
  it("invalidates the same resource in a compatible scope only", async () => {
    const qc = new QueryClient();
    const keys = [
      ["flags.list", { env_id: "e1" }],
      ["flags.get", { env_id: "e1", key: "a" }],
      ["flags.list", { env_id: "e2" }],
      ["scripts.list", { project_id: "p1" }],
    ];
    for (const k of keys) qc.setQueryData(k, {});
    await invalidateOp(qc, "flags.toggle", { env_id: "e1", key: "a" });
    const stale = keys.filter((k) => qc.getQueryState(k)?.isInvalidated);
    expect(stale).toEqual([keys[0], keys[1]]);
  });

  it("refreshes the lists a resource is shown in (direct access in the catalog)", async () => {
    const qc = new QueryClient();
    const keys = [
      ["ai_catalog.list", { env_id: "e1" }],
      ["ai_catalog.list", { env_id: "e2" }],
      ["ai_providers.list", { env_id: "e1" }],
    ];
    for (const k of keys) qc.setQueryData(k, {});
    await invalidateOp(qc, "ai_direct_models.set", { env_id: "e1" });
    expect(keys.filter((k) => qc.getQueryState(k)?.isInvalidated)).toEqual([keys[0]]);
  });

  it("does not re-run analytics results when a definition changes", async () => {
    const qc = new QueryClient();
    const keys = [
      ["insights.list", { env_id: "e1" }],
      ["insights.query", { env_id: "e1", kind: "trends" }],
    ];
    for (const k of keys) qc.setQueryData(k, {});
    await invalidateOp(qc, "insights.create", { env_id: "e1" });
    expect(keys.filter((k) => qc.getQueryState(k)?.isInvalidated)).toEqual([keys[0]]);
  });
});
