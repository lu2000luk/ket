// The owner's example 3 of 03 §8, verbatim (test/types.test.ts checks it still matches the plan).
// 3. Server crash alert. The webhook URL is a secret; plaintext never enters JS. Sync (default): alert rules wait for it (≤ 5 s).
crash.report = async (ctx) => {
  if (ctx.client === ctx.clients("server")) {
    ctx.setPriority(5);                                                // 1–5, 5 = most urgent (OD-06)
    await utils.discordWebhook(secrets.ref("alertsWebhook"), {         // ref = "https://ket-secret.invalid/alertsWebhook"
      content: "@everyone SERVER CRASHED!",
      allowedMentions: { parse: ["everyone"] },
      files: [utils.file("crash.txt", ctx.crash.fullContent)],
    });
  }
};
// Fixture: secret = "https://discord.com/api/webhooks/1/abc"; mock Discord (DNS-pinned in test) receives one multipart POST
// with payload_json.content and files[0]=crash.txt; effect crash.set_priority=5; a pk-reported crash claiming "server" → no call.
export {};
