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
};

export {};
