import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  arrival,
  CAN,
  canState,
  chunks,
  DATASETS,
  datasetLabel,
  type Job,
  newPlans,
  planJobs,
  wranglerFor,
} from "./cloudflare";

describe("cloudflare helpers", () => {
  it("knows the server's datasets and where each is read", () => {
    const file = JSON.parse(
      readFileSync(
        join(process.cwd(), "../../server/priv/cloudflare/logpush_datasets.json"),
        "utf8",
      ),
    ) as { datasets: Record<string, { scopes: string[] }> };
    expect(Object.keys(DATASETS).sort()).toEqual(Object.keys(file.datasets).sort());
    for (const [name, d] of Object.entries(file.datasets))
      expect([...(DATASETS[name] ?? [])].sort(), name).toEqual([...d.scopes].sort());
    expect(datasetLabel("http_requests")).toBe("HTTP requests");
    expect(datasetLabel("audit_logs_v2")).toBe("Audit logs v2");
  });

  it("plans one job per dataset and place, and skips those that exist", () => {
    const plans = planJobs(
      ["http_requests", "workers_trace_events"],
      [
        { id: "z1", name: "example.com" },
        { id: "z2", name: "example.org" },
      ],
      [{ id: "acc", name: "Acme" }],
    );
    expect(plans.map((p) => `${p.dataset} ${p.scope} ${p.place}`)).toEqual([
      "http_requests zone example.com",
      "http_requests zone example.org",
      "workers_trace_events account Acme",
    ]);
    const jobs = [{ dataset: "http_requests", scope: "zone", scope_id: "z2" }] as Job[];
    expect(newPlans(plans, jobs).map((p) => p.scope_id)).toEqual(["z1", "acc"]);
  });

  it("reads a token's abilities, a write never tried counting as its read", () => {
    const [destinations, , metrics] = CAN;
    expect(canState({ destinations_read: true, destinations_write: null }, destinations)).toBe(
      "yes",
    );
    expect(canState({ destinations_read: true, destinations_write: false }, destinations)).toBe(
      "no",
    );
    expect(canState({ analytics_read: null }, metrics)).toBe("unknown");
    expect(canState(undefined, metrics)).toBe("unknown");
  });

  it("tells a test delivery from data", () => {
    const at = "2027-02-01T10:00:00Z";
    expect(arrival(undefined)).toBe("waiting");
    expect(arrival({ verified_at: at, last_delivery_at: null })).toBe("reached");
    expect(arrival({ verified_at: at, last_delivery_at: at })).toBe("receiving");
  });

  it("puts the names of the destinations at hand in the Wrangler lines", () => {
    const guide = {
      destinations: [{ name: "ket-new-traces", signal: "traces" as const }],
      wrangler_toml: 'destinations = ["ket-new-traces"]\n',
    };
    expect(wranglerFor(guide, "toml", [{ name: "ket-shop-traces", signal: "traces" }])).toBe(
      'destinations = ["ket-shop-traces"]',
    );
    expect(wranglerFor(guide, "toml", [])).toBe('destinations = ["ket-new-traces"]');
  });

  it("splits a list into calls of at most n", () => {
    expect(chunks([1, 2, 3], 2)).toEqual([[1, 2], [3]]);
    expect(chunks([], 2)).toEqual([]);
  });
});
