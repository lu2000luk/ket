// The forwarding tab of an integration (21 §5.2, §16): the rules list, the rule form's input, its live preview on real
// items, and a broken filter marked at its place.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/editor/monaco";
import {
  changesOf,
  draftOfRule,
  emptyRule,
  type ForwardRule,
  ruleInput,
} from "@/components/otel/forward-rules";
import { ApiError, type OpInput } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/editor", () => ({
  CodeEditor: (p: CodeEditorProps) => (
    <textarea
      aria-label={p.label}
      data-markers={JSON.stringify(p.markers ?? [])}
      value={p.value}
      onChange={(e) => p.onChange(e.target.value)}
    />
  ),
}));

const at = "2026-12-01T10:00:00Z";
const PERMS = ["integrations:read", "integrations:write", "analytics:read"];

const rule = (over: Partial<ForwardRule> = {}): ForwardRule => ({
  id: "fwd_1",
  position: 1,
  name: "Errors",
  enabled: true,
  signals: ["traces", "logs"],
  filter: "severity >= 17",
  sample_pct: 25,
  keep_errors: true,
  include_pulled: false,
  pii: { mode: "env_policy" },
  attributes: [{ op: "drop", keys: ["http.url"] }],
  batch: {},
  destination: { id: "int_1", name: "tempo", kind: "tempo", status: "on" },
  last_error: null,
  last_error_at: null,
  ...over,
});

const preview = {
  items: [
    {
      signal: "traces",
      service: "web",
      name: "GET /cart",
      time: at,
      rule: "Everything",
      dropped_by: null,
      before: { name: "GET /cart", attributes: { "http.url": "https://a.example/x", plan: "pro" } },
      after: { name: "GET /cart", attributes: { plan: "pro" } },
      merged_into: null,
    },
    {
      signal: "logs",
      service: "web",
      name: "cache hit",
      time: at,
      rule: null,
      dropped_by: "filter",
      before: { body: "cache hit" },
      after: null,
      merged_into: null,
    },
  ],
  matched: 1,
  sampled_out: 0,
  sent: 1,
  unmatched: 1,
  estimate: null,
};

const install = {
  id: "int_1",
  scope: "env",
  env_id: "env_production",
  kind: "tempo",
  name: "tempo",
  provides: ["otel_pull", "otel_federated", "telemetry_sink"],
  config: {},
  enabled: true,
  status: "ok",
  env_overrides: [],
};

function api(ops: Record<string, unknown> = {}) {
  const m = me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")], PERMS)]),
        permissions: PERMS,
      },
    ],
  });
  return mockApi({
    requests: signedIn(m),
    ops: {
      "integrations.kinds": () => ({
        kinds: [{ kind: "tempo", title: "Tempo", category: "observability", syncs: true }],
      }),
      "integrations.get": () => install,
      "integration_runs.list": () => ({ runs: [], next: null }),
      "forward_rules.list": () => ({ rules: [rule()], next: null }),
      "forward_rules.stats": () => ({
        matched: 9,
        sampled_out: 1,
        sent: 8,
        dropped: 0,
        points: [],
      }),
      "forward_rules.preview": () => preview,
      "forward_rules.create": (i: OpInput) => rule({ id: "fwd_2", name: String(i.name) }),
      ...ops,
    },
  });
}
const URL = "/acme/app/production/settings/integrations/int_1?tab=forwarding";
const last = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as Record<string, unknown> | undefined;

describe("rule input", () => {
  it("round-trips a stored rule and never samples metrics", () => {
    expect(ruleInput(draftOfRule(rule()))).toMatchObject({
      signals: ["traces", "logs"],
      filter: "severity >= 17",
      sample_pct: 25,
      attributes: [{ op: "drop", keys: ["http.url"] }],
    });
    expect(ruleInput({ ...emptyRule(), signals: ["metrics"], sample: 10 }).sample_pct).toBe(100);
  });

  it("names what a rule changed", () => {
    const [t] = preview.items;
    expect(changesOf(t.before, t.after as Record<string, unknown>)).toEqual([
      { path: "http.url", before: "https://a.example/x" },
    ]);
  });
});

describe("forwarding tab", () => {
  it("previews the draft on real items while it is written, then creates it", async () => {
    const a = api();
    const r = renderRoute(URL, { api: a });
    expect(await r.findByText("Errors")).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "New rule" }));
    const sheet = within(await r.findByRole("dialog"));
    const pane = await sheet.findByRole("region", { name: "Preview" });
    // the dropped item stays listed with the step that kept it back
    expect(await within(pane).findByText("Filtered")).toBeTruthy();
    expect(within(pane).getByText(/1 changed/)).toBeTruthy();

    await r.user.type(sheet.getByRole("textbox", { name: "Name" }), "Checkout");
    await r.user.type(sheet.getByRole("textbox", { name: "Only items where" }), "severity > 9");
    await waitFor(() =>
      expect(last(a, "forward_rules.preview")).toMatchObject({
        destination: "int_1",
        rule: { filter: "severity > 9" },
      }),
    );
    await r.user.click(sheet.getByRole("button", { name: "Create rule" }));
    await waitFor(() =>
      expect(last(a, "forward_rules.create")).toMatchObject({
        env_id: "env_production",
        destination: "int_1",
        name: "Checkout",
        filter: "severity > 9",
      }),
    );
  });

  it("marks a filter that does not compile and does not save it", async () => {
    const a = api({
      "forward_rules.preview": () => {
        throw new ApiError(400, "invalid_input", "filter: line 1, column 9: expected a value", {
          field: "filter",
          line: 1,
          col: 9,
        });
      },
    });
    const r = renderRoute(URL, { api: a });
    await r.findByText("Errors");
    await r.user.click(r.getByRole("button", { name: "New rule" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.type(sheet.getByRole("textbox", { name: "Only items where" }), "severity");
    expect((await sheet.findByRole("alert")).textContent).toContain("expected a value");
    const field = sheet.getByRole("textbox", { name: "Only items where" });
    expect(JSON.parse(field.getAttribute("data-markers") ?? "[]")[0]).toMatchObject({ col: 9 });
    expect(sheet.getByRole("button", { name: "Create rule" }).hasAttribute("disabled")).toBe(true);
  });
});
