# Long conversations

Conversations that run long cost the most. After ten messages or 50,000 tokens, move the conversation to a cheaper
model for the rest of its life, record an event you can chart, and lower the reasoning effort when this month's
spending is already high.

```ts title=script.ts
capabilities({ events: ["long_conversation"] });

ai.conversation.newMessage = async (ctx) => {
  const c = ctx.conversation;
  if (c.length > 10 || c.usage.tokens > 50_000) {
    // the user comes from ctx; ctx.toJSON() becomes ctx.data in that event's hooks
    await events.trigger("long_conversation", ctx);
    // switching models resets the provider's prompt cache for this conversation
    c.setModel(ctx.models("cheaper"));
    // the whole environment's spending this month
    if (ctx.spending.month.tokens > ctx.config.tokenSpendingWarn) {
      c.setModelReasoningEffort("low");
    }
  }
};
```

## Setup

1. **AI → Models**: an alias `cheaper` pointing at a fast, cheap model.
2. **Config vars**: `tokenSpendingWarn`, a number of tokens per month, for example `5000000`.
3. Optional: send your conversation id in the `ket-conversation-id` header of your AI requests. Without one, Ket
   recognises a conversation by its prompt cache key or its opening messages.

## How it works

- `ai.conversation.newMessage` runs on each request of a conversation, before Ket sends it to the provider. It is
  sync: its effects apply to this request.
- `ctx.conversation.length` counts the messages; `usage.tokens` the tokens used so far.
- `c.setModel(...)` sticks: this request and every later one in the conversation use `cheaper`, until a script
  sets another model.
- `events.trigger("long_conversation", ctx)` stores a server-side event for the conversation's user. Passing
  `ctx` copies the user and puts the context in the event's `data`. Chart it in Insights, or hook it with
  `events.event("long_conversation").trigger`.
- `ctx.spending.month` is the environment's AI usage in the month window; `ctx.user.spending` is the user's.
- `capabilities({ events: ["long_conversation"] })` allows triggering that event and no other.

## Test it

| Input | Result |
|---|---|
| a request carrying 11 messages | effect `ai.conversation.set_model` to `cheaper`, one `long_conversation` event with the conversation in `data` |
| 12 messages while the month's tokens exceed `tokenSpendingWarn` | also `ai.conversation.set_model_reasoning_effort` `low` |
| 3 messages | nothing |

```ts
import { test } from "node:test";
import { configure, expect, fixtures, invoke } from "@ket/script-test";

configure({
  script: "ket/scripts/long-conversations/index.ts",
  models: [{ alias: "default" }, { alias: "cheaper" }],
  config: { tokenSpendingWarn: 1000 },
});

test("the 11th message moves the conversation to the cheaper model", async () => {
  const r = await invoke("ai.conversation.newMessage", fixtures.conversation({ conversation: { length: 11 } }));
  expect(r.effects).toContainEqual({ t: "ai.conversation.set_model", model: "$$ket:alias=cheaper" });
  expect(r.triggered[0]).toMatchObject({ name: "long_conversation" });
});
```

The model in the effect is a placeholder for the alias: Ket resolves it when the request is sent, so changing what
`cheaper` points to takes effect at once.
