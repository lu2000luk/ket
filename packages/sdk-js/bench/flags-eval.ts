// Bench gate for docs/plan/05 §15: F1 (`flags.evaluate`, one flag of 5 rules ≈ 30 KIR nodes, local:
// p99 ≤ 10 µs, OD-50) and F9 (`flags.bootstrap()`, 20 local flags: p99 ≤ 200 µs). Exits 1 over budget.
// Dedicated bench runner only (bench/README.md); needs @ket/wire and @ket/flags-core built:
//   pnpm exec turbo run build --filter=@ket/js^... && pnpm --filter @ket/js bench
import { type FlagPayload, init } from "../src/node.ts";

const F1_P99_US = 10;
const F9_P99_US = 200;

const v = (p: string) => ["v", p];
// Five rules, 30 KIR nodes; the context below matches none of the first four, so all are evaluated.
const rules = [
  { id: "r1", if: ["==", v("user.props.plan"), "enterprise"], serve: "on" },
  {
    id: "r2",
    if: [
      "and",
      [">=", v("user.props.seats"), 50],
      ["in", v("user.props.country"), ["list", "DE", "FR", "IT"]],
    ],
    serve: "on",
  },
  { id: "r3", if: ["v>=", v("app.version"), "9.0.0"], serve: "on" },
  { id: "r4", if: ["fn", "endsWith", v("user.props.email"), "@acme.com"], serve: "on" },
  {
    id: "r5",
    if: ["or", ["==", v("device.os"), "iOS"], ["<", v("user.props.age"), 30]],
    rollout: 50_000,
    split: [
      ["off", 50_000],
      ["on", 50_000],
    ],
  },
];
const flag = (key: string) => ({
  key,
  id: `flg_${key}`,
  fv: 1,
  type: "boolean",
  salt: `salt-${key}`,
  enabled: true,
  variants: [
    ["off", false],
    ["on", true],
  ],
  off: "off",
  prereq: [],
  targets: [],
  rules,
  default: { serve: "off" },
  bucketBy: "user",
  track: true,
  locality: "local",
  exp: null,
});
const payload = {
  v: 1,
  version: 1,
  flags: Array.from({ length: 20 }, (_, i) => flag(`flag-${i}`)),
  sets: {},
  regex: {},
  segments: {},
};

const ket = init("ket_sk_bench", {
  host: "http://127.0.0.1:9",
  flags: { rules: payload as unknown as FlagPayload },
  beforeSend: () => null, // exposures are built and enqueued, never sent
});
const users = Array.from({ length: 1000 }, (_, i) => ({
  user: {
    appId: `u_${i}`,
    props: { plan: "free", seats: 3, country: "US", email: `u${i}@x.io`, age: 20 + (i % 30) },
  },
  device: { os: "Android" },
  app: { version: "2.4.1" },
}));

const pct = (xs: Float64Array) => {
  xs.sort();
  return { p50: xs[xs.length >> 1], p99: xs[Math.floor(xs.length * 0.99)] };
};
const ns = () => process.hrtime.bigint();

function f1(n: number) {
  const out = new Float64Array(n);
  for (let i = 0; i < n; i++) {
    const t = ns();
    ket.flags.evaluate(users[i % users.length], "flag-0", false);
    out[i] = Number(ns() - t) / 1000;
  }
  return pct(out);
}

async function f9(n: number) {
  const out = new Float64Array(n);
  for (let i = 0; i < n; i++) {
    const t = ns();
    // the payload does not mark client visibility, so ask for every flag (stays local)
    JSON.stringify(await ket.flags.bootstrap(users[i % users.length], { clientOnly: false }));
    out[i] = Number(ns() - t) / 1000;
  }
  return pct(out);
}

f1(50_000); // warm-up
const a = f1(200_000);
await f9(2_000);
const b = await f9(20_000);
await ket.shutdown(0);

let failed = false;
for (const [name, r, budget] of [
  ["F1 flags.evaluate, one flag", a, F1_P99_US],
  ["F9 flags.bootstrap, 20 flags", b, F9_P99_US],
] as const) {
  const ok = r.p99 <= budget;
  failed ||= !ok;
  console.log(
    `${ok ? "ok  " : "FAIL"} ${name}: p50 ${r.p50.toFixed(2)} µs, p99 ${r.p99.toFixed(2)} µs (budget ${budget} µs)`,
  );
}
process.exit(failed ? 1 : 0);
