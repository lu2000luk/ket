// `--import @ket/script-test/globals` (what `ket scripts test` passes): node:test's test/describe/hooks and the
// built-in expect as globals, so test files need no imports for them (03 §15.3).
import * as nt from "node:test";
import { type Expect, expect as ketExpect } from "./expect.ts";
import { stop } from "./index.ts";

declare global {
  var test: typeof nt.test;
  var it: typeof nt.it;
  var describe: typeof nt.describe;
  var before: typeof nt.before;
  var after: typeof nt.after;
  var beforeEach: typeof nt.beforeEach;
  var afterEach: typeof nt.afterEach;
  var expect: Expect;
}

Object.assign(globalThis, {
  test: nt.test,
  it: nt.it,
  describe: nt.describe,
  before: nt.before,
  after: nt.after,
  beforeEach: nt.beforeEach,
  afterEach: nt.afterEach,
  expect: ketExpect,
});
// the local workerd of this test file goes with it
nt.after(() => stop());
