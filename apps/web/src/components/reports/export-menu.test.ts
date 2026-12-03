import { describe, expect, test, vi } from "vitest";
import type { Api } from "@/lib/api";
import { exportRun } from "./export-menu";

const fakeApi = (answer: unknown) => {
  const calls: [string, unknown][] = [];
  const api = {
    op: vi.fn(async (name: string, input: unknown) => {
      calls.push([name, input]);
      if (answer instanceof Error) throw answer;
      return answer;
    }),
  } as unknown as Api;
  return { api, calls };
};

describe("report export", () => {
  test("exports the run and downloads its signed link", async () => {
    const { api, calls } = fakeApi({ url: "https://ket.test/api/v1/objects/x", name: "R.zip" });
    const go = vi.fn();
    await exportRun(api, { envId: "env_1", reportId: "rpt_1", runId: "rpr_1", format: "csv" }, go);
    expect(calls).toEqual([
      ["reports.export", { env_id: "env_1", id: "rpt_1", run_id: "rpr_1", format: "csv" }],
    ]);
    expect(go).toHaveBeenCalledWith("https://ket.test/api/v1/objects/x");
  });

  test("without a run it asks for the latest; an error downloads nothing", async () => {
    const { api, calls } = fakeApi(new Error("no run"));
    const go = vi.fn();
    await exportRun(api, { envId: "env_1", reportId: "rpt_1", format: "xlsx" }, go);
    expect(calls[0]).toEqual(["reports.export", { env_id: "env_1", id: "rpt_1", format: "xlsx" }]);
    expect(go).not.toHaveBeenCalled();
  });
});
