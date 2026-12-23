import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { afterEach, test } from "node:test";
import ts from "typescript";
import worker, { type TailItem, toOtlp } from "../src/tail_worker.ts";

const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8");
const items: TailItem[] = JSON.parse(read("./fixtures/trace_items.json"));
const env = { KET_URL: "https://ket.example.com/otlp/v1/logs", KET_KEY: "ket_test" };

const realFetch = globalThis.fetch;
const realError = console.error;
afterEach(() => {
  globalThis.fetch = realFetch;
  console.error = realError;
});

async function run(answers: (number | Error)[]) {
  const calls: { url: string; init: RequestInit }[] = [];
  const errors: string[] = [];
  globalThis.fetch = (async (url: string, init: RequestInit) => {
    const answer = answers[calls.length];
    calls.push({ url, init });
    if (answer instanceof Error) throw answer;
    return new Response("the reason", { status: answer });
  }) as typeof fetch;
  console.error = (line: string) => errors.push(line);
  const waiting: Promise<unknown>[] = [];
  worker.tail(items, env, { waitUntil: (p) => waiting.push(p) });
  await Promise.all(waiting);
  return { calls, errors };
}

// server/test/ket/cloudflare/tail_worker_test.exs posts this file to Ket's OTLP receiver
test("trace items become the OTLP request that Ket's tests decode", () => {
  const file = "../../../server/test/support/fixtures/cloudflare/tail_logs.json";
  const got = `${JSON.stringify(toOtlp(items), null, 2)}\n`;
  if (process.env.UPDATE) writeFileSync(new URL(file, import.meta.url), got);
  assert.equal(got, read(file));
  assert.ok(!got.includes("token=abc"));
});

test("server/priv/cloudflare/tail_worker.js is the build of this source", () => {
  const { config } = ts.parseConfigFileTextToJson("tsconfig.json", read("../tsconfig.json"));
  const { options } = ts.convertCompilerOptionsFromJson(config.compilerOptions, ".");
  const { outputText } = ts.transpileModule(read("../src/tail_worker.ts"), {
    compilerOptions: { ...options, newLine: ts.NewLineKind.LineFeed },
  });
  const built = read("../../../server/priv/cloudflare/tail_worker.js");
  assert.equal(built, outputText, "run pnpm --filter @ket/cloudflare-tail build");
});

test("a run is posted once with the key", async () => {
  const { calls, errors } = await run([200]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, env.KET_URL);
  assert.equal(new Headers(calls[0].init.headers).get("authorization"), "Bearer ket_test");
  assert.deepEqual(JSON.parse(calls[0].init.body as string), toOtlp(items));
  assert.deepEqual(errors, []);
});

test("a failure of Ket or the network is tried again, a refusal is not; what stays is logged without the key", async () => {
  assert.equal((await run([503, 200])).calls.length, 2);
  assert.equal((await run([new Error("reset"), 200])).errors.length, 0);
  assert.match((await run([503, 503])).errors[0], /answered 503: the reason/);

  const { calls, errors } = await run([401]);
  assert.equal(calls.length, 1);
  assert.match(errors[0], /answered 401.*KET_KEY/);
  assert.ok(!errors[0].includes(env.KET_KEY));
});
