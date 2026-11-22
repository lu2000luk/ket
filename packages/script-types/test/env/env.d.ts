// The 03 §7 example output of `ket types`, used as the generated-types fixture.
declare global { namespace Ket { interface Register {
  events: { "eventId": { plan?: string }; "long_conversation": Ket.JsonObject; "$pageview": { $current_url: string } };
  config: { maxFreeUserDiscount: number; tokenSpendingWarn: number };
  secrets: "alertsWebhook";
  models: "default" | "cheaper" | "getUserHookedIntoProduct__smarterModel";
  clients: "server" | "web" | "ios";
  connectors: { kv: "redis"; main: "postgres" };
  userKv: { suggestedDiscount: number };
  userProps: { plan?: string; email?: string; creation_date?: string };
  flags: { "new-checkout": boolean; "pricing-page": "control" | "a" | "b" };
  computed: { "pricing:discount": number };
  cohorts: "power-users";
} } } export {};
