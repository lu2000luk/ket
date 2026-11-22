// Installs the script globals (03 §7). A generated `__ket_main.js` imports this first, then the user's entry, then `./entry.ts`.
import * as api from "./api.ts";
import { cur, hook, setCapabilities } from "./core.ts";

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
      "experiments",
      "behavior",
      "policies",
      "http",
      "webhooks",
    ].map((k) => [k, (rest as Record<string, unknown>)[k]]),
  ),
  utils,
  secrets,
  hook,
  capabilities: setCapabilities,
});

// Plain fetch() leaves through the host's Egress; tag it with the exact invocation so Egress never has to guess (03 §5.5).
// Elixir follows redirects (each hop re-checked, credentials dropped across origins), so workerd must not.
const rawFetch = globalThis.fetch;
globalThis.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
  const req = new Request(input, init);
  const headers = new Headers(req.headers);
  const inv = cur();
  headers.set("ket-invocation", inv.id);
  headers.set("ket-redirect", req.redirect);
  headers.set("ket-seq", String(inv.nextFetchSeq()));
  return rawFetch(new Request(req, { headers, redirect: "manual" }));
};
