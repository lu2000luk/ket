// With the generated-types fixture (test/env/env.d.ts): the project's names narrow the API.
events.event("eventId").trigger = async (ctx) => {
  expectType<Equal<typeof ctx.event.props, Readonly<{ plan?: string }>>>();
  expectType<Equal<typeof ctx.config.maxFreeUserDiscount, number>>();
  const kv = utils.app.db("kv");
  expectType<Equal<typeof kv, Ket.RedisClient>>();
  const main = utils.app.db("main");
  expectType<Equal<typeof main, Ket.SqlClient>>();
  // @ts-expect-error a config var the project does not define
  sink(ctx.config.notDefined);
};

// observability connector kinds (12 §7.2) narrow to their own clients
expectType<Equal<Ket.ConnectorClient<"prometheus">, Ket.PrometheusClient>>();
expectType<Equal<Ket.ConnectorClient<"loki">, Ket.LokiClient>>();
expectType<Equal<Ket.ConnectorClient<"tempo">, Ket.TempoClient>>();
async function observability(prom: Ket.PrometheusClient, tempo: Ket.TempoClient) {
  const r = await prom.queryRange("sum(rate(http_requests_total[5m]))", { step: "1m" });
  expectType<Equal<typeof r.step, number>>();
  const t = await tempo.trace("4bf92f3577b34da6a3ce929d0e0e4736");
  sink(r.series[0]?.points[0]?.[1], t.spans.length);
  // @ts-expect-error a trace id is a string
  await tempo.trace(42);
}
sink(observability);

// utils.ket with generated peers (21 §10): Op names, inputs and outputs come from ket types
async function peers() {
  const partner = utils.ket.connect("partner");
  const r = await partner.op("flags.list", { limit: 5 }, { timeoutMs: 800 });
  expectType<Equal<typeof r.flags, ReadonlyArray<{ key?: string | null }> | null | undefined>>();
  await partner.op("flags.list");
  await partner.op("computed.set", { key: "score", value: 1 });
  // @ts-expect-error computed.set needs its input
  await partner.op("computed.set");
  // @ts-expect-error a limit is a number
  await partner.op("flags.list", { limit: "5" });
  // an Op the generated file does not have stays open
  sink((await partner.op("cohorts.list", { anything: true })).cohorts);
  sink(await utils.ket.connect("another").op("flags.list"));
}
sink(peers);

crash.report = async (ctx) => {
  // known slugs autocomplete; others are still accepted (Open<...>) and checked at runtime
  sink(ctx.clients("server"), ctx.clients("staging-box"));
};

export {};
