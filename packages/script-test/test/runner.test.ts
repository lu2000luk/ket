// `ket scripts test` end to end: it finds *.test.ts beside the scripts, runs each in its own node:test process with
// @ket/script-test's globals, KET_SCRIPT set to the script the file tests, and fails when a test fails.
import assert from "node:assert/strict";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { main } from "@ket/cli";

// inside this package (no package.json of its own), so "@ket/script-test" resolves by self-reference
const root = join(fileURLToPath(new URL("./", import.meta.url)), `.tmp-${process.pid}`);
after(() => rmSync(root, { recursive: true, force: true }));

const SCRIPT = `capabilities({ kv: "write" });
events.event("signup").trigger = async (ctx) => {
  await ctx.user.kv.set("greeted", ctx.config.greeting ?? "hi");
};
`;
const TEST = (want: string) => `import { fixtures, invoke, kv } from "@ket/script-test";
test("signup greets", async () => {
  const r = await invoke("events.trigger:signup", fixtures.event("signup"));
  expect(r.status).toBe("ok");
  expect(kv.get("usr_local000001", "greeted")).toBe(${JSON.stringify(want)});
});
`;

async function run(args: string[]) {
  let out = "";
  const code = await main(args, { out: (s) => (out += s), err: (s) => (out += s), cwd: root });
  return { code, out };
}

test("passing and failing test files", async () => {
  mkdirSync(join(root, "scripts"), { recursive: true });
  writeFileSync(
    join(root, "ket.config.json"),
    JSON.stringify({ dev: { config: { greeting: "hello" } } }),
  );
  writeFileSync(join(root, "scripts", "greet.ts"), SCRIPT);
  writeFileSync(join(root, "scripts", "greet.test.ts"), TEST("hello"));
  const ok = await run(["scripts", "test"]);
  assert.equal(ok.code, 0, ok.out);
  assert.match(ok.out, /1 test files passed/);

  writeFileSync(join(root, "scripts", "greet.test.ts"), TEST("bye"));
  const bad = await run(["scripts", "test", "greet"]);
  assert.equal(bad.code, 1, bad.out);
  assert.match(bad.out, /1 of 1 test files failed/);
});
