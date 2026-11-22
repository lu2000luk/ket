// Example 1 without its capabilities line: smartDecide must be refused (03 §9.4).
ai.onRequest.initialPickModel = async (ctx) => {
  if (ctx.requestedModel === ctx.models("default"))
    return await utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() });
};

export {};
