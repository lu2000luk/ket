import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { bundleRuntime, runtimePath } from "../build.ts";

test("the vendored script runtime is up to date (run `pnpm --filter @ket/script-runtime build`)", async () => {
  expect(readFileSync(runtimePath, "utf8")).toBe(await bundleRuntime());
});
