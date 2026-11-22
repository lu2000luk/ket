// The owner's example 1 of 03 §8, verbatim (test/types.test.ts checks it still matches the plan).
// 1. Smart model pick — the owner's plain assignment form works as-is.
// Because this script declares ai:["decide"], manifest extraction raises the sync deadline of its
// AI request hooks to 400 ms default / 1000 ms max (§6.2); the deploy diff shows the TTFT cost.
capabilities({ ai: ["decide"] });

ai.onRequest.initialPickModel = async (ctx) => {
  // creation_date mapping (normative): the app-sent property if present, else Ket's first-seen time.
  // ctx.user.id/appId are synchronous; props are prefetched by default for ai.onRequest.* (≤ 5 ms wait).
  const created = utils.time(ctx.user?.props.creation_date) ?? ctx.user?.createdAt;
  if (created !== undefined && created > utils.today() - utils.days(1)) {   // created since the start of yesterday (project timezone)
    return ctx.models("getUserHookedIntoProduct__smarterModel");           // alias from the dashboard
  } else if (ctx.requestedModel === ctx.models("default")) {
    return await utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() });
    // smartDecide resolves undefined on timeout/failure → the requested model is kept
  }
  // returning undefined keeps ctx.requestedModel
};
// Fixture: user with props.creation_date = now-2h → smarterModel; user created 3 d ago + model "default" + decider mock picks "cheaper" → cheaper;
// decider mock sleeps 2 s → requested model, invocation status "ok" (smartDecide undefined), hook p99 ≤ 400 ms.
export {};
