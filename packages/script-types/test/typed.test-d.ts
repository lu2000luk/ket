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

crash.report = async (ctx) => {
  // known slugs autocomplete; others are still accepted (Open<...>) and checked at runtime
  sink(ctx.clients("server"), ctx.clients("staging-box"));
};

export {};
