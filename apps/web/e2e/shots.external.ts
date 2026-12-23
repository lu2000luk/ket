// Screenshot fixtures of external scripts (12 §5, #233): the create dialog, the form of `ket.external.json` for n8n,
// Windmill and a journey node, its JSON view, a test with the tool's answer, and an external invocation.
import { mockError } from "@ket/api/mock";
import type { Fixture, Shot } from "./shots.manifest";
import { catalog, listOps, scriptOps } from "./shots.scripts";

const AREA = "external";
const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const HEAD = "a".repeat(40);

const SCRIPT = {
  id: "scr_7",
  slug: "order-sync",
  name: "Order sync",
  runtime: "external",
  origin: "dashboard",
  updated_at: ago(12),
  live: [
    {
      env_id: "env_production",
      track: "stable",
      status: "active",
      version_id: "scv_01hx3k9x7d2",
      rollout_bp: 10_000,
    },
  ],
};

const install = (kind: string, name: string, config: Record<string, unknown>, more = {}) => ({
  id: `int_${name}`,
  kind,
  name,
  scope: "project",
  enabled: true,
  status: "ok",
  config,
  provides: ["script_source", "notification_channel"],
  credential_keys: ["signing_secret"],
  ...more,
});
const INSTALLS = [
  install("n8n", "n8n", { base_url: "https://n8n.example.com" }),
  install("node_red", "plant-floor", { base_url: "https://nodered.example.com" }),
  install("activepieces", "activepieces", { base_url: "https://cloud.activepieces.com" }),
  install("windmill", "windmill", { base_url: "https://app.windmill.dev", workspace: "acme" }),
  install("workflow", "old-relay", { url: "https://relay.example.com/ket" }, { enabled: false }),
];

const file = (m: unknown) => `${JSON.stringify(m, null, 2)}\n`;
const ORDERS = file({
  hooks: [
    { id: "events.trigger.background:order_paid", durable: true },
    { id: "schedules.cron:nightly-reconcile", cron: "0 3 * * 1", timezone: "Europe/Rome" },
    { id: "crash.issueCreated.background" },
  ],
  external: {
    integration: "n8n",
    path: "ket/orders",
    mode: "async",
    timeout_ms: 10_000,
    pii: "masked",
  },
});
const NODE = file({
  hooks: [{ id: "journeys.node:score", node: { name: "Lead score", outputs: ["high", "low"] } }],
  external: {
    integration: "windmill",
    path: "f/ket/score_lead",
    target: "flow",
    mode: "reply",
    timeout_ms: 20_000,
    pii: "full",
  },
});
const EMPTY = file({ hooks: [], external: { integration: "", mode: "async", pii: "masked" } });

const ops = (text: string): Record<string, Fixture> => ({
  ...scriptOps,
  "scripts.get": SCRIPT,
  "scripts.hooks_catalog": { hooks: catalog, registered: [] },
  "integrations.list": { integrations: INSTALLS, next: null },
  "integrations.kinds": { kinds: [] },
  "git_trees.get": {
    commit: HEAD,
    path: "scripts/order-sync",
    entries: ["ket.external.json", "script.json"].map((p) => ({
      type: "blob",
      path: `scripts/order-sync/${p}`,
      name: p,
      sha: `blob_${p}`,
    })),
  },
  "git_blobs.get": (i: Record<string, unknown>) => ({
    encoding: "utf-8",
    content:
      i.sha === "blob_script.json"
        ? '{\n  "name": "Order sync",\n  "runtime": "external"\n}\n'
        : text,
  }),
  "script_versions.create": { id: "scv_01hx3m2p4q8", number: 5, status: "ready", build_ms: 3 },
});

const answer = (status: number, body: string, extra = {}) => ({
  inv_id: "inv_01hx400k3m",
  hook: "events.trigger.background:order_paid",
  status: status < 300 ? "ok" : "error",
  mode: "async",
  result: null,
  effects: [],
  would_do: [],
  spans: [],
  wall_us: 184_000,
  logs: [
    {
      level: status < 300 ? "info" : "error",
      message: `POST https://n8n.example.com/webhook/ket/orders ${status} 184 ms`,
    },
  ],
  response: {
    url: "https://n8n.example.com/webhook/ket/orders",
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "x-powered-by": "Express",
      date: "Tue, 22 Dec 2026 09:12:44 GMT",
    },
    body,
    external_ref: status < 300 ? "18422" : null,
    request_bytes: 1_284,
  },
  ...extra,
});

const invocations: Record<string, Fixture> = {
  ...ops(ORDERS),
  "script_invocations.list": {
    invocations: Array.from({ length: 9 }, (_, i) => ({
      inv_id: `inv_01hx4${String(i).padStart(2, "0")}k3m`,
      ts: ago(i * 11 + 1),
      hook:
        i % 3 === 1 ? "schedules.cron:nightly-reconcile" : "events.trigger.background:order_paid",
      status: i === 2 ? "rejected" : "ok",
      runtime: "external",
      external_ref: i === 2 ? null : String(18_422 - i),
      wall_us: 90_000 + ((i * 7919) % 400_000),
      ctx_ref: i % 4 === 0 ? `cap/inv_${i}.json` : null,
      error: i === 2 ? { name: "status_429", message: "slow down" } : null,
    })),
    next: null,
  },
  "script_invocations.get": {
    invocation: {
      inv_id: "inv_01hx400k3m",
      ts: ago(1),
      hook: "events.trigger.background:order_paid",
      status: "ok",
      runtime: "external",
      external_ref: "18422",
      wall_us: 184_000,
      version_id: "scv_01hx3k9x7d2",
      node: "ket@app-1",
      ctx_ref: "cap/inv_0.json",
    },
    logs: [
      {
        seq: 1,
        ts: ago(1),
        level: "info",
        message: "POST https://n8n.example.com/webhook/ket/orders 200 184 ms",
        attrs: {
          method: "POST",
          url: "https://n8n.example.com/webhook/ket/orders",
          status: 200,
          duration_ms: 184,
          response: '{"message":"Workflow was started","executionId":"18422"}',
        },
      },
    ],
    spans: [],
    capture: {
      ctx: {
        event: { name: "order_paid", props: { total: 129.9, currency: "EUR" } },
        user: { id: "usr_42" },
      },
    },
  },
};

const route = "/acme/app/production/scripts/order-sync";

export const EXTERNAL_SHOTS: Shot[] = [
  {
    area: AREA,
    name: "create",
    route: "/acme/app/production/scripts",
    ops: { ...ops(ORDERS), ...listOps },
    play: async (page) => {
      await page.getByRole("button", { name: "New script" }).first().click();
      await page.getByRole("textbox", { name: "Name" }).fill("Order sync");
      await page.getByRole("tab", { name: "Another tool" }).click();
    },
  },
  { area: AREA, name: "form", route, ops: ops(ORDERS), waitFor: "Hooks" },
  { area: AREA, name: "form-empty", route, ops: ops(EMPTY), waitFor: "Hooks" },
  {
    area: AREA,
    name: "form-no-catalog",
    route,
    ops: {
      ...ops(ORDERS),
      "scripts.hooks_catalog": () => {
        throw mockError("invalid_input", "the hook catalog could not be read", { status: 400 });
      },
    },
    waitFor: "the hook catalog could not be read",
  },
  { area: AREA, name: "form-node", route, ops: ops(NODE), waitFor: "Hooks" },
  {
    area: AREA,
    name: "form-hook-picker",
    route,
    ops: ops(ORDERS),
    waitFor: "Hooks",
    play: async (page) => {
      await page.getByRole("button", { name: "Add hook" }).click();
      await page.getByRole("combobox", { name: "Hook: Choose a hook" }).click();
      await page.getByRole("listbox").waitFor();
    },
  },
  {
    area: AREA,
    name: "form-hook-menu",
    route,
    ops: ops(ORDERS),
    waitFor: "Hooks",
    play: async (page) => {
      await page
        .getByRole("button", { name: "Actions for events.trigger.background:order_paid" })
        .click();
      await page.getByRole("menu").waitFor();
    },
  },
  {
    area: AREA,
    name: "json",
    route,
    ops: ops(ORDERS),
    waitFor: "Hooks",
    play: async (page) => {
      await page.getByRole("tab", { name: "JSON" }).click();
      await page.getByRole("button", { name: "script.json", exact: true }).waitFor();
      await page.locator(".view-line").first().waitFor();
    },
  },
  {
    area: AREA,
    name: "test-ok",
    route,
    ops: {
      ...ops(ORDERS),
      "scripts.test": answer(200, '{"message":"Workflow was started","executionId":"18422"}'),
    },
    waitFor: "Hooks",
    play: async (page) => {
      await page.getByRole("button", { name: "Send test" }).click();
      await page.getByText("Workflow was started").first().waitFor();
      await page.getByRole("button", { name: /^Headers/ }).click();
    },
  },
  {
    area: AREA,
    name: "test-refused",
    route,
    ops: {
      ...ops(ORDERS),
      "scripts.test": answer(
        404,
        'The requested webhook "POST ket/orders" is not registered. The workflow must be active for a production URL to run successfully.',
        {
          error: {
            name: "status_404",
            message:
              "no workflow listens at this address; activate it and check its path (the test URL works only while the n8n editor listens): The requested webhook is not registered.",
          },
        },
      ),
    },
    waitFor: "Hooks",
    play: async (page) => {
      await page.getByRole("button", { name: "Send test" }).click();
      await page.getByText("status_404").first().waitFor();
    },
  },
  { area: AREA, name: "invocations", route: `${route}/invocations`, ops: invocations },
  {
    area: AREA,
    name: "invocation-detail",
    route: `${route}/invocations`,
    ops: invocations,
    play: async (page) => {
      await page.getByRole("button", { name: /^(?!More).*Open invocation inv_01hx400k3m/ }).click();
      await page.getByText("Workflow was started").first().waitFor();
    },
  },
];
