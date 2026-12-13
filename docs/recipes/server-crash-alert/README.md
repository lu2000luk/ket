# Server crash alert

When your backend crashes, mark the crash most urgent and post it to a Discord channel with `@everyone` and the
full crash report attached. Crashes from browsers and phones stay quiet.

```ts title=script.ts
crash.report = async (ctx) => {
  if (ctx.client === ctx.clients("server")) {
    ctx.setPriority(5); // 1 to 5, 5 is the most urgent
    // the webhook URL is a secret: the script only ever sees a reference to it
    await utils.discordWebhook(secrets.ref("alertsWebhook"), {
      content: "@everyone SERVER CRASHED!",
      allowedMentions: { parse: ["everyone"] },
      files: [utils.file("crash.txt", ctx.crash.fullContent)],
    });
  }
};
```

## Setup

1. In Discord: **Server settings → Integrations → Webhooks → New webhook**, pick the channel, copy the URL.
2. In Ket: **Secrets → New secret**, name `alertsWebhook`, value the webhook URL, in each environment that should
   alert.
3. Have a client named `server` in the project, and report your backend's crashes with a secret key that is bound
   to it, or that names `client: "server"` in the crash.

See [Secrets](../../scripts/config-and-secrets.md#secrets) for how secret references work.

## How it works

- `crash.report` runs for every crash Ket stores, before alert rules see it. It is sync, so the priority it sets
  is what the alert rules match (it waits up to 5 s).
- `ctx.client` is the client the crash came from: the key's bound client, else the slug the crash names when the
  key may claim it. A public key may only claim browser and app clients, so a browser cannot trigger this alert.
  `ctx.clients("server")` returns the slug, and throws `unknown_client` on a typo.
- `ctx.setPriority(5)` is an effect: Ket applies it to the crash after the handler returns.
- `secrets.ref("alertsWebhook")` is a placeholder URL. Ket puts the real URL in when the request leaves the
  runtime, so the secret never enters your code, logs or captured inputs.
- `utils.discordWebhook` sends one multipart request: the message as `payload_json` and the attachment as
  `files[0]`. `allowedMentions` lets `@everyone` ping.
- `ctx.crash.fullContent` is the whole report as readable text, with personal data scrubbed, at most 256 KiB.

This script declares no capabilities: setting a crash's priority is an effect of the hook, and webhook helpers need
none.

## Test it

| Input | Result |
|---|---|
| a crash from the `server` client | effect `crash.set_priority` 5, one POST to the webhook with `crash.txt` |
| a crash from `web` | no effect, no request |

```ts
import { test } from "node:test";
import { expect, fixtures, invoke, mockFetch } from "@ket/script-test";

test("a server crash pages the team", async () => {
  const discord = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
  const r = await invoke("crash.report", fixtures.crash({ client: "server" }), {
    script: "ket/scripts/server-crash-alert/index.ts",
    secrets: { alertsWebhook: "https://discord.com/api/webhooks/1/abc" },
  });
  expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
  expect(discord.calls).toHaveLength(1);
});
```

## Variations

- Slack instead: `utils.slackWebhook(secrets.ref("opsSlack"), { text: ... })`.
- Only new problems: register on `crash.issueCreated` instead, which runs once per new issue.
- Do not hold up alert rules: use `crash.report.background`. The webhook is still sent, and the priority is
  applied to the stored crash when it arrives, after the alert rules ran.
