// S2 measurement harness (deferred to the end-of-milestone benchmark pass; run on Linux).
//   node bench.ts [--versions 10000] [--keep 256] [--pad-kb 100] [--sample-every 100] [--port 19200]
// Phase "keep":  load --keep distinct versions and leave them loaded -> MB per isolate, cold latency.
// Phase "churn": load then evict --versions distinct versions, one at a time -> RSS over time
//                (memory stable?), cold latency at scale, eviction leaves nothing loaded.
// Prints one JSON object to stdout; progress goes to stderr.
import assert from "node:assert/strict";
import { parseArgs } from "node:util";
import workerd from "workerd";
import { start } from "./harness.ts";

const { values } = parseArgs({
  options: {
    versions: { type: "string", default: "10000" },
    keep: { type: "string", default: "256" },
    "pad-kb": { type: "string", default: "100" },
    "sample-every": { type: "string", default: "100" },
    port: { type: "string", default: "19200" },
  },
});
const versions = Number(values.versions);
const keep = Number(values.keep);
const padKb = Number(values["pad-kb"]);
const every = Number(values["sample-every"]);
const port = Number(values.port);

const pct = (xs: number[], p: number) => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1)];
};
const stats = (xs: number[]) => ({
  n: xs.length,
  p50: pct(xs, 50),
  p99: pct(xs, 99),
  max: Math.max(...xs),
});

async function timedInvoke(wd: Awaited<ReturnType<typeof start>>, key: string) {
  const t = performance.now();
  const res = await wd.invoke(key);
  const ms = performance.now() - t;
  assert.equal(res.status, 200, `${key}: ${JSON.stringify(res.error)}`);
  return ms;
}

async function keepPhase() {
  const wd = await start({ port, padKb });
  try {
    await timedInvoke(wd, "warmup"); // first load pays one-off process costs
    const rss0 = wd.rssMb();
    const cold: number[] = [];
    const rss: [number, number][] = [[0, rss0]];
    for (let i = 1; i <= keep; i++) {
      cold.push(await timedInvoke(wd, `keep_${i}`));
      if (i % every === 0 || i === keep) rss.push([i, wd.rssMb()]);
      if (i % 1000 === 0) console.error(`keep ${i}/${keep}`);
    }
    const warm: number[] = [];
    for (let i = 1; i <= Math.min(keep, 1000); i++) warm.push(await timedInvoke(wd, `keep_${i}`));
    const rssEnd = rss.at(-1)?.[1] ?? rss0;
    return {
      loaded: (await wd.health()).loaded,
      idleRssMb: rss0,
      mbPerIsolate: (rssEnd - rss0) / keep,
      coldMs: stats(cold),
      warmMs: stats(warm),
      rss,
    };
  } finally {
    await wd.stop();
  }
}

async function churnPhase() {
  const wd = await start({ port, padKb });
  try {
    await timedInvoke(wd, "warmup");
    await wd.evict("warmup");
    const cold: number[] = [];
    const rss: [number, number][] = [[0, wd.rssMb()]];
    for (let i = 1; i <= versions; i++) {
      const key = `churn_${i}`;
      cold.push(await timedInvoke(wd, key));
      assert.equal((await wd.evict(key)).evicted, true);
      if (i % every === 0 || i === versions) rss.push([i, wd.rssMb()]);
      if (i % 1000 === 0) console.error(`churn ${i}/${versions}`);
    }
    // Drift after the first 10 % (allocator warm-up) is the "memory stable" signal.
    const base = rss[Math.max(1, Math.floor(rss.length / 10))][1];
    const end = rss.at(-1)?.[1] ?? base;
    return {
      loadedAfter: (await wd.health()).loaded,
      bundleFetches: wd.fetches.size,
      coldMs: stats(cold),
      rssStartMb: rss[0][1],
      rssEndMb: end,
      rssMaxMb: Math.max(...rss.map(([, m]) => m)),
      driftMbPer1k: ((end - base) / Math.max(1, versions * 0.9)) * 1000,
      rss,
    };
  } finally {
    await wd.stop();
  }
}

const keepResult = await keepPhase();
const churnResult = await churnPhase();
console.log(
  JSON.stringify(
    {
      env: {
        platform: process.platform,
        arch: process.arch,
        node: process.version,
        workerd: process.env.WORKERD ?? workerd.version,
      },
      params: { versions, keep, padKb, every },
      keep: keepResult,
      churn: churnResult,
    },
    null,
    2,
  ),
);
