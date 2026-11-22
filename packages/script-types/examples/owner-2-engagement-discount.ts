// The owner's example 2 of 03 §8, verbatim (test/types.test.ts checks it still matches the plan).
// 2. Engagement discount. Prefetch avoids a bridge round trip for the KV read.
capabilities({ kv: "write", connectors: { kv: "read" } });

events.event("eventId").trigger = hook({ prefetch: { kv: ["suggestedDiscount"] } }, async (ctx) => {
  // verified: a public-key client can claim any appId; only a Ket user token (01 §4.7) or a server key proves it.
  if (ctx.user?.appId && ctx.user.verified && ctx.userTriggerCount > 10) {   // triggered more than 10 times
    if ((await utils.app.db("kv").get(`plan:${ctx.user.appId}`)) === "free") {   // the customer's own Redis
      await ctx.user.kv.set("suggestedDiscount", (old) =>                         // Ket User Store, CAS updater (idempotent per event uuid)
        Math.min(utils.int(old) + 5, ctx.config.maxFreeUserDiscount));            // capped at the config value (OD-03)
    }
  }
}); // sync (default): this user's later hooked events wait for it, so each sees the previous write (§6.3)
// the app reads suggestedDiscount via GET /c/v1/users/{app_user_id}/kv?keys=suggestedDiscount (sk) or the server SDK
// Fixture: 11 verified events → suggestedDiscount = 5; the same batch replayed to a second node + WAL replay → still 5;
// 11 unverified (pk, no token) events → no write.
export {};
