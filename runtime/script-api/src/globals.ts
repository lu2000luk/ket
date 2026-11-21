// Installs the script globals (03 §7). A generated `__ket_main.js` imports this first, then the user's entry, then `./entry.ts`.
import * as api from "./api.ts";
import { hook, setCapabilities } from "./core.ts";

const { utils, secretsApi: secrets, ...rest } = api;
Object.assign(globalThis, {
  ...Object.fromEntries(
    [
      "events",
      "users",
      "sessions",
      "cohorts",
      "crash",
      "feedback",
      "ai",
      "flags",
      "journeys",
      "messaging",
      "schedules",
      "jobs",
      "computed",
      "http",
      "webhooks",
    ].map((k) => [k, (rest as Record<string, unknown>)[k]]),
  ),
  utils,
  secrets,
  hook,
  capabilities: setCapabilities,
});
