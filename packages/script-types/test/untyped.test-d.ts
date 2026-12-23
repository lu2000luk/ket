// Without generated types (no .ket/env.d.ts): plain-JS scripts type-check; names are open strings.
crash.report = async (ctx) => {
  // biome-ignore lint/suspicious/noExplicitAny: untyped config is any by design (03 §7)
  expectType<Equal<typeof ctx.config.anything, any>>();
  ctx.setPriority(5);
  // @ts-expect-error a priority is a number 1..5, not a string (03 §8 normalization)
  ctx.setPriority("5");
  sink(ctx.clients("anything"), ctx.models("whatever").id);
};

events.event("any_event").trigger = async (ctx) => {
  expectType<Equal<typeof ctx.event.props, Readonly<Ket.JsonObject>>>();
  const db = utils.app.db("main");
  sink(await db.query("select 1"), await db.get("k"));
};

crash.report.background = async (ctx) => {
  sink(ctx.crash.fullContent);
};

// @ts-expect-error unknown hook families do not exist
crash.nope = async () => {};

schedules.cron("ramp", "0 9 * * 1").run = async () => {
  const r = flags.flag("checkout").rollout("r2");
  const p = await r.set({
    mode: "linear",
    from: 1000,
    to: 100000,
    step: 10000,
    every_ms: 86400000,
  });
  expectType<Equal<typeof p.status, "active" | "paused" | "halted" | "completed" | "cancelled">>();
  sink(await r.pause("hold"), await flags.rolloutPlans({ status: "paused" }));
  // @ts-expect-error a plan is steps or linear
  await r.set({ mode: "random" });
  // guarded rollouts and scheduled changes (05 §5.2, §5.3)
  const g = await r.checkGuards({ dryRun: true });
  expectType<Equal<typeof g.halted, "pause" | "rollback" | null>>();
  const sc = await flags
    .flag("checkout")
    .schedule({ enabled: true }, { at: "2026-12-01T09:00:00Z" });
  expectType<Equal<typeof sc.status, "pending" | "applied" | "failed" | "cancelled">>();
  sink(
    await flags.scheduledChange(sc.id).cancel("not yet"),
    await flags.scheduledChanges({ status: "pending" }),
  );
  // @ts-expect-error a patch names state fields only
  await flags.flag("checkout").schedule({ name: "x" }, { at: "2026-12-01T09:00:00Z" });
};

capabilities({ kv: "write", connectors: { main: "read" }, ai: ["decide"] });
// @ts-expect-error kv takes "read" | "write"
capabilities({ kv: "admin" });

// experiments (05 §8): results and the stats engine are typed
capabilities({ experiments: "write" });
schedules.cron("exp", "0 * * * *").run = async () => {
  const latest = await experiments.results("checkout-v2");
  if (latest) expectType<Equal<typeof latest.result.engine, "frequentist" | "bayesian">>();
  const res = await experiments.compute({
    control: "off",
    variants: [{ variant: "off", n: 10 }],
    metrics: [{ metric: "m", type: "binomial", variants: [{ variant: "off", n: 10, sum_y: 1 }] }],
  });
  sink(
    res.srm.ok,
    res.metrics[0]?.variants[0]?.p,
    (await experiments.power({ mean: 0.1, sd: 0.3, mde: 0.05 })).n_per_arm,
  );
  const ro = await experiments.readout("checkout-v2");
  expectType<
    Equal<
      typeof ro.verdict,
      "no_data" | "untrustworthy" | "guardrail_breached" | "ship" | "keep_control" | "inconclusive"
    >
  >();
  sink(
    ro.banners[0]?.code,
    res.banners.length,
    (await experiments.restart("checkout-v2")).stop_reason,
  );
  // @ts-expect-error metric types are a closed set
  const bad: Ket.ExperimentComputeInput["metrics"][number]["type"] = "median";
  sink(bad);
};
// @ts-expect-error experiments takes "read" | "write"
capabilities({ experiments: "admin" });

// policies (05 §8.6): models carry the bias flag and the fit state
capabilities({ policies: "write" });
schedules.cron("pol", "0 4 * * *").run = async () => {
  const p = policies.policy("checkout");
  await p.update({ preset: "aggressive", deltaSource: "observational" });
  const m = await p.model();
  expectType<Equal<typeof m.state, "ready" | "learning" | "blocked">>();
  sink(
    m.biased,
    m.badge,
    (await p.fit({ wait: true })).model?.version,
    (await policies.list()).next,
  );
  // @ts-expect-error presets are a closed set
  await p.update({ preset: "reckless" });
  const r = await p.results();
  expectType<Equal<typeof r.control, "holdout" | "explore" | null>>();
  sink(
    r.badge,
    r.arms[0]?.share,
    (await p.check()).halted,
    (await p.explain({ id: "usr_1" })).badge,
  );
};

// policies.target / policies.decide hooks (03 §6.2, 05 §8.6.6)
policies.policy("checkout").target = async (ctx) => {
  sink(ctx.policy.target, ctx.policy.dims.length);
  return { dims: { "evt:purchase": 2, "evt:checkout_view": 1.5 } };
};
policies.policy("checkout").decide = async (ctx) => {
  const out: Record<string, Ket.PolicyAssignment | null> = {};
  for (const u of ctx.batch) if ((u.dims["evt:refund"] ?? 0) > 2) out[u.userId] = null;
  sink(ctx.policy.modelVersion, ctx.batch[0]?.scores[0]?.margin, ctx.batch[0]?.current);
  return out;
};
// @ts-expect-error a target is {dims} or {cohort}
policies.policy("checkout").target = async () => ({ vector: [1, 2] });
behavior.vector({ id: "usr_1" }, "core").then((v) => sink(v?.dims, v?.cluster));

// utils.ket and utils.obs (21 §10): without generated types every Op is open
capabilities({ ketPeers: { partner: "write" }, obs: "read" });
schedules.cron("peers", "0 * * * *").run = async (ctx) => {
  const partner = utils.ket.connect("partner", { env: "shop/prod" });
  sink((await partner.op("flags.list")).flags, await partner.op("flags.get", { key: "a" }));
  const r = await partner.sql<{ n: number }>(
    "SELECT count() AS n FROM events",
    {},
    { dialect: "ketql" },
  );
  sink(r.rows[0]?.n, (await partner.info()).dataKinds);
  await partner.events.trigger("synced", { user: { appId: "u1" }, props: { from: "shop" } });
  await partner.events.trigger("synced", ctx);
  sink((await partner.users.get({ appId: "u1" }))?.props.plan);
  sink((await partner.insights.run("ins_1", { range: "7d" })).data[0]);
  sink(await partner.flags.get("beta", { appId: "u1" }), await partner.computed.get("score"));
  const spans = await utils.obs.query({
    shape: "trace_search",
    query: { service: "api" },
    sources: "all",
  });
  sink(spans.partial, spans.sources[0]?.status);
  sink(await utils.obs.promql("up"), await utils.obs.logql('{app="api"}', { limit: 10 }));
  sink(await utils.obs.traceql("{ status = error }"), await utils.obs.sources());
  // @ts-expect-error a peer user has no kv
  sink((await partner.users.get({ appId: "u1" }))?.kv);
};
// @ts-expect-error obs only reads
capabilities({ obs: "write" });

export {};
