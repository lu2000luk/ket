// hook({deps}) (03 §6.4): locally a cached hook runs every time, with the server's read-only bridge.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { configure, expect, fixtures, invoke, stop } from "../src/index.ts";

const dir = mkdtempSync(join(tmpdir(), "ket-deps-"));
const script = join(dir, "router.ts");
writeFileSync(
  script,
  `capabilities({ kv: "write" });
ai.onRequest.initialPickModel = hook({ deps: ["user.props.plan"] }, async (ctx) => {
  if (ctx.user?.props.plan === "write") await ctx.user.kv.set("seen", true);
  return ctx.user?.props.plan === "pro" ? ctx.models("smart") : ctx.models("fast");
});
`,
);
configure({
  root: fileURLToPath(new URL("./", import.meta.url)),
  models: [
    { alias: "smart", usageDescription: "best" },
    { alias: "fast", usageDescription: "cheap" },
  ],
});
after(async () => {
  await stop();
  rmSync(dir, { recursive: true, force: true });
});

const ctx = (plan: string) =>
  fixtures.for("ai.onRequest.initialPickModel", { user: { props: { plan } } });

test("a deps hook runs on every invoke and reads freely", async () => {
  const a = await invoke("ai.onRequest.initialPickModel", ctx("pro"), { script });
  const b = await invoke("ai.onRequest.initialPickModel", ctx("free"), { script });
  expect(a.status).toBe("ok");
  expect(b.status).toBe("ok");
  expect(a.result).not.toEqual(b.result);
});

test("its writes fail with read_only_cached_hook", async () => {
  const r = await invoke("ai.onRequest.initialPickModel", ctx("write"), { script });
  expect(r.status).toBe("error");
  expect(r.error?.message ?? "").toMatch(/read_only_cached_hook|only read/);
});
