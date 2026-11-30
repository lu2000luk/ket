// capabilities("all") (R-26): every capability check passes, the hook variant's allowlist still denies.
capabilities("all");

ai.onRequest.initialPickModel = async (ctx) => {
  if (ctx.request.lastUserMessage === "flip") {
    // a request-path sync hook may not toggle flags, whatever the capabilities
    await flags.flag("checkout").setState({ enabled: false, comment: "from a request hook" });
    return undefined;
  }
  return await utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() });
};

events.event("signup").trigger = async (ctx) => {
  events.trigger("welcome", ctx);
  await jobs.enqueue("send-mail", {});
};

export {};
