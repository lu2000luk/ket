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
};

capabilities({ kv: "write", connectors: { main: "read" }, ai: ["decide"] });
// @ts-expect-error kv takes "read" | "write"
capabilities({ kv: "admin" });

export {};
