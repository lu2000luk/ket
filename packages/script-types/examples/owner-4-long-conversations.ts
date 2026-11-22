// The owner's example 4 of 03 §8, verbatim (test/types.test.ts checks it still matches the plan).
// 4. Long conversations → cheaper model. Sync hook: effects apply to this request and stick for the rest of the conversation.
capabilities({ events: ["long_conversation"] });

ai.conversation.newMessage = async (ctx) => {
  const c = ctx.conversation;
  if (c.length > 10 || c.usage.tokens > 50_000) {
    events.trigger("long_conversation", ctx);   // user detected from ctx; ctx.toJSON() becomes ctx.data in that event's hooks
    c.setModel(ctx.models("cheaper"));          // prompt-cache keys are per provider+model: switching resets cache
    if (ctx.spending.month.tokens > ctx.config.tokenSpendingWarn) {   // environment-wide spending (OD-04)
      c.setModelReasoningEffort("low");
    }
  }
};
// Fixture: request carrying 11 messages → that request and request 12 route to "cheaper" (sync, OD-05); event long_conversation
// stored with data.conversation; env month tokens above tokenSpendingWarn → effort "low" on the same request.
export {};
