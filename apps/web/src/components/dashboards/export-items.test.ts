import { describe, expect, test, vi } from "vitest";
import type { Api } from "@/lib/api";
import { exportLink, startExport } from "./export-items";

const fakeApi = (answers: Record<string, unknown[]>) => {
  const calls: [string, unknown][] = [];
  const api = {
    op: vi.fn(async (name: string, input: unknown) => {
      calls.push([name, input]);
      const next = answers[name]?.shift();
      if (next instanceof Error) throw next;
      return next;
    }),
  } as unknown as Api;
  return { api, calls };
};
const noWait = async () => {};

describe("dashboard export", () => {
  test("follows the export until it is written, then returns its link", async () => {
    const { api, calls } = fakeApi({
      "exports.get_adhoc": [{ status: "pending" }, { status: "running" }, { status: "succeeded" }],
      "exports.download": [{ url: "https://ket.test/api/v1/objects/x" }],
    });
    await expect(exportLink(api, "env_1", "exr_1", noWait)).resolves.toBe(
      "https://ket.test/api/v1/objects/x",
    );
    expect(calls.filter(([n]) => n === "exports.get_adhoc")).toHaveLength(3);
    expect(calls.at(-1)).toEqual(["exports.download", { env_id: "env_1", id: "exr_1" }]);
  });

  test("a failed export rejects with its error", async () => {
    const { api } = fakeApi({ "exports.get_adhoc": [{ status: "failed", error: "boom" }] });
    await expect(exportLink(api, "env_1", "exr_1", noWait)).rejects.toThrow("boom");
  });

  test("startExport queues dashboards.export with the format and variables", async () => {
    const { api, calls } = fakeApi({
      "dashboards.export": [new Error("unavailable")],
    });
    await startExport(api, {
      envId: "env_1",
      id: "overview",
      format: "xlsx",
      variables: { range: "30d" },
    });
    expect(calls[0]).toEqual([
      "dashboards.export",
      { env_id: "env_1", id: "overview", format: "xlsx", variables: { range: "30d" } },
    ]);
  });
});
