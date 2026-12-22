// Compliance pages (OXU-229, 06 §5, 08 §2.5) against the mocked API client: PII & privacy, retention, data requests,
// consent records, encryption, the compliance kit and the org audit log. Masked values must show as masked.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { OpName } from "@/lib/api";
import type { Me } from "@/lib/session";
import { matrixChanges } from "@/routes/$org.$project.$env.compliance.pii";
import { cancelable, progressOf } from "@/routes/$org.$project.$env.compliance.requests.$requestId";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const READ = ["compliance:read", "dsr:read", "projects:read"];
const ADMIN = [...READ, "compliance:admin", "dsr:write", "data:export", "pii:read"];
const base = "/acme/app/production";

function who(perms = ADMIN, orgPerms: string[] = []): Me {
  return me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")], perms)], "owner"),
        permissions: orgPerms,
      },
    ],
  });
}

type Handler = (input: Record<string, unknown>) => unknown;
const api = (m: Me, ops: Partial<Record<OpName, Handler>> = {}) =>
  mockApi({ requests: signedIn(m), ops });
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

const off = (el: HTMLElement) =>
  el.hasAttribute("disabled") ||
  el.getAttribute("aria-disabled") === "true" ||
  el.hasAttribute("data-disabled");

const matrix = {
  secret: {
    event_props: "redact",
    crash: "redact",
    breadcrumbs: "redact",
    feedback: "redact",
    ai_outbound: "redact",
  },
  contact: {
    event_props: "redact",
    crash: "redact",
    breadcrumbs: "redact",
    feedback: "flag_only",
    ai_outbound: "redact",
  },
  identifier: {
    event_props: "redact",
    crash: "redact",
    breadcrumbs: "redact",
    feedback: "keep",
    ai_outbound: "redact",
  },
};

const piiOps = (over: Partial<Record<OpName, Handler>> = {}) => ({
  "privacy_settings.get": () => ({
    env_id: "env_production",
    ip_mode: "drop",
    geo_precision: "city",
    ua_mode: "parsed",
  }),
  "pii_rules.list": () => ({
    env_id: "env_production",
    production: true,
    detectors: [
      { name: "credit_card", class: "secret", builtin: true, enabled: true, locked: true },
      { name: "email", class: "contact", builtin: true, enabled: true, locked: false },
      { name: "phone", class: "contact", builtin: true, enabled: false, locked: false },
    ],
    actions: matrix,
    next: null,
  }),
  "pii_findings.list": () => ({
    findings: [
      {
        id: "pif_1",
        context: "event_props",
        detector: "email",
        class: "contact",
        action: "redact",
        path: "/properties/note",
        ref: "evt-1",
        inserted_at: "2026-11-20T10:00:00Z",
      },
    ],
    next: null,
  }),
  ...over,
});

describe("matrixChanges", () => {
  it("keeps only the cells that differ", () => {
    const draft = { ...matrix, contact: { ...matrix.contact, event_props: "hash" } };
    expect(matrixChanges(matrix, draft)).toEqual({ contact: { event_props: "hash" } });
    expect(matrixChanges(matrix, matrix)).toEqual({});
  });
});

describe("progressOf", () => {
  it("counts done and skipped tasks; a complete request is 100", () => {
    const tasks = [
      { state: "done" as const },
      { state: "skipped" as const },
      { state: "running" as const },
    ];
    expect(progressOf({ status: "processing", tasks })).toBe(67);
    expect(progressOf({ status: "complete", tasks })).toBe(100);
    expect(progressOf({ status: "received", tasks: [] })).toBe(0);
    // physical deletes still running: not 100 until complete
    expect(progressOf({ status: "logically_complete", tasks })).toBe(67);
  });

  it("cancelable mirrors the server: object/restrict until canceled, others before processing", () => {
    expect(cancelable({ type: "restrict", status: "complete" })).toBe(true);
    expect(cancelable({ type: "object", status: "complete" })).toBe(true);
    expect(cancelable({ type: "object", status: "canceled" })).toBe(false);
    expect(cancelable({ type: "erase", status: "resolving" })).toBe(true);
    expect(cancelable({ type: "erase", status: "processing" })).toBe(false);
    expect(cancelable({ type: "access", status: "processing" })).toBe(false);
  });
});

describe("PII & privacy", () => {
  it("lists detectors and findings; toggling a built-in sends the disabled list", async () => {
    const a = api(who(), piiOps({ "pii_rules.update": () => piiOps()["pii_rules.list"]({}) }));
    const { findByRole, user } = renderRoute(`${base}/compliance/pii`, { api: a });
    const table = await findByRole("table", { name: "Detectors" });
    // a production env locks secret detectors
    expect(off(within(table).getByRole("switch", { name: "Detector credit_card" }))).toBe(true);
    await user.click(within(table).getByRole("switch", { name: "Detector email" }));
    await waitFor(() =>
      expect(calls(a, "pii_rules.update")).toEqual([
        { env_id: "env_production", disabled: ["phone", "email"] },
      ]),
    );
    const findings = await findByRole("table", { name: "PII review queue" });
    expect(within(findings).getByText("/properties/note")).toBeTruthy();
  });

  it("runs the sandbox and shows the scrubbed result with its findings", async () => {
    const a = api(
      who(READ),
      piiOps({
        "pii_rules.test": () => ({
          result: "mail [redacted:email]",
          findings: [{ detector: "email", class: "contact", action: "redact", path: "" }],
          dropped: false,
          flagged: [],
        }),
      }),
    );
    const { findByRole, findByText, queryAllByRole, user } = renderRoute(`${base}/compliance/pii`, {
      api: a,
    });
    await user.type(await findByRole("textbox", { name: "Sample text" }), "mail ada@example.com");
    await user.click(await findByRole("button", { name: "Run scrubber" }));
    expect(await findByText("mail [redacted:email]")).toBeTruthy();
    expect(calls(a, "pii_rules.test")).toEqual([
      { env_id: "env_production", text: "mail ada@example.com", context: "event_props" },
    ]);
    const t = await findByRole("table", { name: "Sandbox findings" });
    expect(within(t).getByText("email")).toBeTruthy();
    // read-only without compliance:admin: nothing to save, detectors cannot be switched
    expect(off(await findByRole("switch", { name: "Detector email" }))).toBe(true);
    expect(queryAllByRole("button", { name: "Save" })).toEqual([]);
  });
});

describe("retention", () => {
  const policy = {
    env_id: "env_production",
    data_kind: "events",
    days: 365,
    default_days: 365,
    min_days: 30,
    max_days: 3650,
    custom: false,
    stores: "ClickHouse events",
    updated_at: null,
  };

  it("asks before shortening, then reports what happens to existing data", async () => {
    const a = api(who(), {
      "retention_policies.list": () => ({ policies: [policy] }),
      "retention_policies.update": (i) => ({
        policy: { ...policy, days: i.days, custom: true },
        existing_data: "deleted_at_next_window",
      }),
    });
    const { findByRole, findByText, user } = renderRoute(`${base}/compliance/retention`, {
      api: a,
    });
    const input = await findByRole("spinbutton", { name: "Days to keep events" });
    await user.clear(input);
    await user.type(input, "90");
    await user.click(await findByRole("button", { name: "Save" }));
    const dialog = await findByRole("alertdialog");
    expect(calls(a, "retention_policies.update")).toEqual([]);
    await user.click(within(dialog).getByRole("button", { name: "Shorten retention" }));
    await waitFor(() =>
      expect(calls(a, "retention_policies.update")).toEqual([
        { env_id: "env_production", data_kind: "events", days: 90 },
      ]),
    );
    expect(await findByText(/deleted at the next daily window/)).toBeTruthy();
  });

  it("asks before a reset to a shorter default, then saves null", async () => {
    const custom = { ...policy, days: 1000, custom: true };
    const a = api(who(), {
      "retention_policies.list": () => ({ policies: [custom] }),
      "retention_policies.update": () => ({ policy, existing_data: "deleted_at_next_window" }),
    });
    const { findByRole, user } = renderRoute(`${base}/compliance/retention`, { api: a });
    await user.click(await findByRole("button", { name: "Use default" }));
    const dialog = await findByRole("alertdialog");
    expect(within(dialog).getByText(/older than 365 days/)).toBeTruthy();
    expect(calls(a, "retention_policies.update")).toEqual([]);
    await user.click(within(dialog).getByRole("button", { name: "Shorten retention" }));
    await waitFor(() =>
      expect(calls(a, "retention_policies.update")).toEqual([
        { env_id: "env_production", data_kind: "events", days: null },
      ]),
    );
  });
});

const request = (over: Record<string, unknown> = {}) => ({
  id: "dsr_1",
  env_id: "env_production",
  type: "access",
  status: "processing",
  subject: { kind: "app_user_id", value: null },
  reference: "ZD-1",
  region: "gdpr",
  jurisdiction: "gdpr",
  options: {},
  requested_by: "mem_1",
  requested_at: "2026-11-20T10:00:00Z",
  deadline_at: "2026-12-20T10:00:00Z",
  logically_done_at: null,
  completed_at: null,
  error: null,
  tasks: [
    { store: "app:user_kv", state: "done", rows_affected: 3, attempts: 1, error: null },
    { store: "ch:events", state: "queued", rows_affected: null, attempts: 0, error: null },
  ],
  report_url: null,
  export_ready: false,
  export_expires_at: null,
  ...over,
});

describe("data requests", () => {
  it("lists requests with masked subjects and creates one", async () => {
    const a = api(who(), {
      "dsr.list": () => ({ requests: [request()], next: null }),
      "dsr.create": () => request({ id: "dsr_2", subject: { kind: "email", value: "a@x.io" } }),
      "dsr.get": () => request({ id: "dsr_2", subject: { kind: "email", value: "a@x.io" } }),
    });
    const { findByRole, findByText, user, router } = renderRoute(`${base}/compliance/requests`, {
      api: a,
    });
    const table = await findByRole("table", { name: "Data requests" });
    expect(await within(table).findByText("masked")).toBeTruthy();
    await user.click(await findByRole("button", { name: "New request" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Subject" }), "u_42");
    await user.click(within(dialog).getByRole("button", { name: "Create request" }));
    await waitFor(() =>
      expect(calls(a, "dsr.create")).toEqual([
        {
          env_id: "env_production",
          type: "access",
          subject: { app_user_id: "u_42" },
          jurisdiction: "gdpr",
          options: { retain_consent_proof: true, include_derived: true },
        },
      ]),
    );
    await waitFor(() =>
      expect(router.state.location.pathname).toBe(`${base}/compliance/requests/dsr_2`),
    );
    expect(await findByText("a@x.io")).toBeTruthy();
  });

  it("shows progress per store, downloads a ready export and cancels", async () => {
    const assign = vi.spyOn(globalThis.location, "assign").mockImplementation(() => undefined);
    const a = api(who(), {
      "dsr.get": () =>
        request({
          status: "resolving",
          export_ready: true,
          export_expires_at: "2026-11-27T10:00:00Z",
        }),
      "dsr.download": () => ({ url: "https://ket/objects/x", expires_at: "2026-11-20T10:15:00Z" }),
      "dsr.cancel": () => request({ status: "canceled" }),
    });
    const { findByRole, user } = renderRoute(`${base}/compliance/requests/dsr_1`, { api: a });
    const tasks = await findByRole("table", { name: "Store tasks" });
    expect(within(tasks).getByText("ch:events")).toBeTruthy();
    expect((await findByRole("progressbar")).getAttribute("aria-valuenow")).toBe("50");
    await user.click(await findByRole("button", { name: "Download export" }));
    await waitFor(() => expect(assign).toHaveBeenCalledWith("https://ket/objects/x"));
    expect(calls(a, "dsr.download")).toEqual([{ env_id: "env_production", id: "dsr_1" }]);
    await user.click(await findByRole("button", { name: "Cancel request" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Cancel request" }),
    );
    await waitFor(() =>
      expect(calls(a, "dsr.cancel")).toEqual([{ env_id: "env_production", id: "dsr_1" }]),
    );
  });

  it("hides the area without dsr:read", async () => {
    const { findByText } = renderRoute(`${base}/compliance/requests`, {
      api: api(who(["compliance:read"])),
    });
    expect(await findByText("No access")).toBeTruthy();
  });
});

describe("consent records", () => {
  it("shows masked ids and no user filter without pii:read", async () => {
    const a = api(who(READ), {
      "consent_configs.get": () => ({ env_id: "env_production", mode: "auto", region_map: {} }),
      "consent_records.list": () => ({
        records: [
          {
            id: "c1",
            ts: "2026-11-20T10:00:00Z",
            app_user_id: null,
            anonymous_id: null,
            distinct_id: null,
            granted: ["analytics"],
            source: "banner",
            region: "DE",
            gpc: true,
          },
        ],
        next: null,
      }),
    });
    const { findByRole, queryByRole } = renderRoute(`${base}/compliance/consent`, { api: a });
    const table = await findByRole("table", { name: "Consent records" });
    expect(await within(table).findByText("masked")).toBeTruthy();
    expect(within(table).getByText("analytics")).toBeTruthy();
    expect(within(table).getByText("GPC")).toBeTruthy();
    expect(queryByRole("textbox", { name: "User" })).toBeNull();
  });
});

describe("encryption", () => {
  it("lists data keys, rotates after confirming; vault only for instance admins", async () => {
    const a = api(who(), {
      "env_data_keys.list": () => ({
        keys: [{ kid: "env_production:1", state: "active", wrap_kid: "k1" }],
        encrypted_kinds: ["exports", "attachments"],
      }),
      "env_data_keys.rotate": () => ({ kid: "env_production:2" }),
    });
    const { findByRole, findByText, queryByText, user } = renderRoute(
      `${base}/compliance/encryption`,
      { api: a },
    );
    expect(await findByText("env_production:1")).toBeTruthy();
    expect(await findByText("attachments")).toBeTruthy();
    expect(queryByText("Vault")).toBeNull();
    await user.click(await findByRole("button", { name: "Rotate key" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Rotate key" }),
    );
    await waitFor(() =>
      expect(calls(a, "env_data_keys.rotate")).toEqual([{ env_id: "env_production" }]),
    );
  });
});

describe("compliance kit", () => {
  it("lists controls and subprocessors and builds the evidence pack", async () => {
    const assign = vi.spyOn(globalThis.location, "assign").mockImplementation(() => undefined);
    const a = api(who(ADMIN, ["compliance:read", "compliance:admin"]), {
      "compliance.controls": () => ({
        controls: [
          {
            id: "access",
            tsc: "CC6.1",
            iso: ["A.5.15"],
            area: "Logical access",
            control: "RBAC",
            status: "built",
            evidence: ["members.json"],
          },
        ],
      }),
      "compliance.subprocessors": () => ({
        items: [{ category: "ai_provider", name: "Anthropic", host: "api.anthropic.com" }],
        markdown: "# Subprocessors",
      }),
      "compliance.privacy_notice": () => ({ markdown: "## Analytics" }),
      "compliance.evidence_export": () => ({
        url: "https://ket/objects/pack",
        files: ["README.md"],
      }),
    });
    const { findByRole, findByText, user } = renderRoute(`${base}/compliance/kit`, { api: a });
    expect(await findByText("Logical access")).toBeTruthy();
    expect(await findByText("Anthropic")).toBeTruthy();
    expect(await findByText("## Analytics")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Build and download" }));
    await waitFor(() => expect(assign).toHaveBeenCalledWith("https://ket/objects/pack"));
    expect(calls(a, "compliance.evidence_export")).toEqual([{ org_id: "org_acme", days: 90 }]);
    expect(await findByText("README.md")).toBeTruthy();
  });
});

describe("audit log", () => {
  const entry = {
    id: "aud_1",
    op: "read:dsr.download",
    actor_kind: "member",
    actor_id: "mem_1",
    resource_type: "dsr",
    resource_id: "dsr_1",
    env_id: "env_production",
    changes: { enabled: [false, true] },
    via: "rest",
    at: "2026-11-20T10:00:00Z",
  };
  const ops = (over: Partial<Record<OpName, Handler>> = {}) => ({
    "audit.list": () => ({ entries: [entry], next: null }),
    "audit.checkpoints": () => ({
      checkpoints: [{ day: "2026-11-19", entry_count: 4, root_hash: "ab", prev_root_hash: "00" }],
    }),
    "audit_sinks.list": () => ({ sinks: [], next: null }),
    ...over,
  });

  it("filters the log, exports it and verifies the chain", async () => {
    const created: string[] = [];
    URL.createObjectURL = (b: Blob) => {
      void b.text().then((t) => created.push(t));
      return "blob:x";
    };
    URL.revokeObjectURL = () => undefined;
    const a = api(
      who(READ, ["audit:read", "data:export"]),
      ops({
        "audit.export": () => ({
          format: "csv",
          content: "id,op\r\naud_1,x\r\n",
          rows: 1,
          next: null,
        }),
        "audit.verify": () => ({
          ok: false,
          from: "2026-10-20",
          to: "2026-11-19",
          days: [{ day: "2026-11-19", status: "mismatch", entry_count: 5, checkpoint_count: 4 }],
        }),
      }),
    );
    const { findByRole, findByText, user } = renderRoute("/acme/settings/audit", { api: a });
    const log = await findByRole("table", { name: "Log" });
    expect(await within(log).findByText("read:dsr.download")).toBeTruthy();
    expect(within(log).getByText("APP / Production")).toBeTruthy();
    await user.type(await findByRole("textbox", { name: "Op" }), "flags.*");
    await user.click(await findByRole("button", { name: "Apply" }));
    await waitFor(() =>
      expect(calls(a, "audit.list").at(-1)).toEqual({
        org_id: "org_acme",
        op: "flags.*",
        limit: 50,
      }),
    );
    await user.click(await findByRole("button", { name: "Export" }));
    await user.click(await findByRole("menuitem", { name: "Export as CSV" }));
    await waitFor(() => expect(created).toEqual(["id,op\r\naud_1,x\r\n"]));
    expect(calls(a, "audit.export")).toEqual([
      { org_id: "org_acme", op: "flags.*", format: "csv", limit: 10_000, after: undefined },
    ]);
    await user.click(await findByRole("button", { name: "Verify" }));
    expect(await findByText("Problems found")).toBeTruthy();
    expect(await findByText("mismatch")).toBeTruthy();
  });

  it("creates, tests and deletes sinks (compliance:admin)", async () => {
    const sink = {
      id: "asi_1",
      name: "SIEM",
      kind: "webhook",
      config: { url: "https://siem.example.com" },
      enabled: true,
      delivered_count: 3,
      failures: 0,
    };
    const a = api(
      who(READ, ["audit:read", "compliance:admin"]),
      ops({
        "audit_sinks.list": () => ({ sinks: [sink], next: null }),
        "audit_sinks.create": () => sink,
        "audit_sinks.test": () => ({ ok: true, latency_ms: 12 }),
        "audit_sinks.delete": () => ({}),
      }),
    );
    const { findByRole, findByText, user } = renderRoute("/acme/settings/audit", { api: a });
    await user.click(await findByRole("button", { name: "More actions for SIEM" }));
    await user.click(await findByRole("menuitem", { name: "Test" }));
    expect(await findByText("Probe delivered in 12 ms")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Add sink" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Archive");
    await user.type(
      within(dialog).getByRole("textbox", { name: "Settings (JSON)" }),
      '{{"url": "https://a.example"}',
    );
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(calls(a, "audit_sinks.create")).toEqual([
        {
          org_id: "org_acme",
          kind: "webhook",
          name: "Archive",
          config: { url: "https://a.example" },
        },
      ]),
    );
    await user.click(await findByRole("button", { name: "More actions for SIEM" }));
    await user.click(await findByRole("menuitem", { name: "Delete" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Delete" }),
    );
    await waitFor(() =>
      expect(calls(a, "audit_sinks.delete")).toEqual([{ org_id: "org_acme", id: "asi_1" }]),
    );
  });

  it("is not reachable without audit:read", async () => {
    const { findByText } = renderRoute("/acme/settings/audit", { api: api(who(READ)) });
    expect(await findByText("No access")).toBeTruthy();
  });
});
