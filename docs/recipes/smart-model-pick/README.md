# Smart model pick

Give users who signed up since yesterday your best model, so their first sessions impress. For everyone else who
asks for the default model, let a fast decision model pick the cheapest alias that can handle the message.

```ts title=script.ts
capabilities({ ai: ["decide"] });

ai.onRequest.initialPickModel = async (ctx) => {
  // the signup date your app sends, else the time Ket first saw the user
  const created = utils.time(ctx.user?.props.creation_date) ?? ctx.user?.createdAt;
  if (created !== undefined && created > utils.today() - utils.days(1)) {
    // created since the start of yesterday, in the project's timezone
    return ctx.models("getUserHookedIntoProduct__smarterModel");
  } else if (ctx.requestedModel === ctx.models("default")) {
    // undefined on a timeout or failure, which keeps the requested model
    return await utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() });
  }
  // returning undefined keeps ctx.requestedModel
};
```

## Setup

1. **AI → Models**: create three aliases.

   | Alias | Points to | Usage description |
   |---|---|---|
   | `default` | the model your app asks for | general purpose |
   | `cheaper` | a fast, cheap model | fast and cheap |
   | `getUserHookedIntoProduct__smarterModel` | your best model | the best model |

   `ctx.models.forDeciding()` offers the decision model every alias that has a usage description, so write them
   for it: what each model is good at.
2. Send AI requests through Ket's gateway with `model: "default"` (or the alias's provider model).
3. Optional: send `creation_date` as a user property (`ket.identify(id, { creation_date: "2026-12-01" })`) so
   "new" means new to your app, not new to Ket.

## How it works

- `ai.onRequest.initialPickModel` runs before Ket sends a request to a provider. What it returns becomes the
  request's model: an alias (`ctx.models(...)`) or `undefined` to keep the requested one.
- `ctx.user` is known at once on AI requests; its properties are prefetched (up to a 5 ms wait), so reading
  `props.creation_date` costs no extra call.
- `utils.smartDecide` with `mode: "pickModel"` asks the environment's decision model (alias `ket.decider`, by
  default the cheapest catalog model with JSON output) to choose among the candidates for the request's last user
  message. Answers are cached 10 minutes per input. On a timeout or error it resolves `undefined`.
- Declaring `ai: ["decide"]` raises this script's deadline on AI request hooks to 400 ms (at most 1 s), because
  the decision is a model round trip. That time is added to the request's time to first token; the deploy dialog
  shows the cost.
- On an error or a timeout the hook fails open: the request keeps its model.

## Test it

| Input | Result |
|---|---|
| a user with `props.creation_date` two hours ago | `getUserHookedIntoProduct__smarterModel` |
| a user first seen three days ago, model `default`, the decider picks `cheaper` | `cheaper` |
| the same, with a decider that takes 2 s | the requested model; the invocation still ends `ok` |
| a version without `capabilities({ ai: ["decide"] })` | `error`: the bridge asks for `ai: ["decide"]` |

With [`@ket/script-test`](../../scripts/testing.md#test-locally-with-ketscript-test):

```ts
import { test } from "node:test";
import { configure, expect, fixtures, invoke, mockOp } from "@ket/script-test";

configure({
  models: [
    { alias: "default", usageDescription: "general purpose" },
    { alias: "cheaper", usageDescription: "fast and cheap" },
    { alias: "getUserHookedIntoProduct__smarterModel", usageDescription: "the best model" },
  ],
});

test("the decider picks for older users", async () => {
  mockOp("ai.smart_decide", { choice: "cheaper" });
  const user = fixtures.user({ createdAt: Date.now() - 3 * 86_400_000 });
  const r = await invoke("ai.onRequest.initialPickModel", fixtures.aiRequest({ user }), {
    script: "ket/scripts/smart-model-pick/index.ts",
  });
  expect(r.result).toBe("cheaper");
});
```

## Variations

- Only for some users: add `when: "user.props.plan == 'free'"` with `hook({ when }, handler)` so the script does
  not run at all for others.
- Classify instead of pick: `utils.smartDecide({ mode: "classify", labels: ["code", "chat"] })`, then map labels
  to aliases yourself.
