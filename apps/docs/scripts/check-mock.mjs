// check:mock (30 §16): every Op of ket.json through the mock engine over REST (the shipped standalone validators,
// routing, auth, store, examples): each example request must pass its validator and the answer must validate
// against the Op's response schema. An Op without an example runs with a schema sample of its input. 100 %, or
// exit 1 with the failures.
//   pnpm --filter @ket/docs data && pnpm --filter @ket/docs check:mock
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { makeAjv } from "../app/mock/build.ts";
import { createEngine } from "../app/mock/engine.ts";
import { fromDir } from "../app/mock/node.ts";
import { toRequest } from "../app/mock/request.ts";
import { sample, sampleCtx } from "../app/mock/sample.ts";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
const dir = join(app, ".data", process.env.DOCS_VERSION ?? "latest", "mock");
if (!existsSync(join(dir, "index.json"))) {
  console.error("check:mock: run `node scripts/data.mjs` first");
  process.exit(1);
}
const deps = fromDir(dir);
const failures = [];
let calls = 0;
let ops = 0;
const tagNames = [...new Set(deps.index.routes.map((r) => r[3]))];
for (const name of tagNames) {
  const tag = await deps.tag(name);
  const ajv = makeAjv(tag.schemas, false);
  for (const op of Object.values(tag.ops)) {
    ops++;
    const respond =
      op.response && op.responseType === "application/json" ? ajv.compile(op.response) : null;
    const inputs = op.examples.length
      ? op.examples.map((e) => e.input)
      : [sample(op.input, sampleCtx(op.id, tag.schemas))];
    for (const input of inputs) {
      calls++;
      // a fresh engine per call: one example's delete never hides the next one's object
      const engine = createEngine({ ...deps, now: () => Date.UTC(2026, 5, 1) });
      const req = toRequest(op, input);
      const r = await engine.rest({
        method: req.method,
        url: req.url,
        headers: { authorization: "Bearer ket_pat_mock", "content-type": "application/json" },
        body: req.body && op.bodyType === "application/json" ? JSON.stringify(req.body) : undefined,
      });
      const where = `${op.id} ${JSON.stringify(input).slice(0, 120)}`;
      if (r.op !== op.id) failures.push(`${where}: routed to ${r.op ?? "nothing"}`);
      else if (r.status !== 200)
        failures.push(`${where}: ${r.status} ${JSON.stringify(r.body).slice(0, 300)}`);
      else if (respond && !respond(r.body))
        failures.push(
          `${where}: answer fails the response schema: ${ajv.errorsText(respond.errors).slice(0, 300)}`,
        );
    }
  }
}
const pct = (((calls - failures.length) / calls) * 100).toFixed(1);
console.log(`check:mock: ${ops} Ops, ${calls} calls, ${pct} % pass`);
if (failures.length) {
  console.error(failures.join("\n"));
  process.exit(1);
}
