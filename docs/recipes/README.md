# Recipes

Complete scripts to copy into a project. Each recipe's `script.ts` runs in CI against the local runtime, with the
fixtures its page describes, so the code on these pages works as shown.

AI:

- [Smart model pick](smart-model-pick/README.md): the best model for new users, a fast decider for everyone else
- [Long conversations](long-conversations/README.md): move long or expensive conversations to a cheaper model

Users and growth:

- [Engagement discount](engagement-discount/README.md): grow a free user's discount as they keep coming back
- [Identity verification](identity-verification/README.md): user tokens, so Ket can trust the user ids your app
  sends

Crashes:

- [Server crash alert](server-crash-alert/README.md): page the team on Discord when a server crashes

## Use a recipe

1. Create a script in the dashboard (**Scripts → New script**) or a `ket/scripts/<slug>/index.ts` file, and paste
   the recipe's `script.ts`.
2. Create what the recipe's **Setup** lists: config vars, secrets, model aliases, connectors.
3. Test it with the recipe's inputs in the **Test** panel, then deploy.

See [Write a script](../scripts/writing.md) and [Test a script](../scripts/testing.md).
