// Ket to Ket (21 §8, §16): the shares editor and its key, the pairing flow from both sides, and a connected peer.
import { fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/editor/monaco";
import { typedEnd } from "@/components/peering/code";
import { askInput, peerName } from "@/components/peering/connect";
import { draftOfShare, emptyShare, shareInput } from "@/components/peering/share-editor";
import type { KetShare, Pairing, Peer, PeeringRequest } from "@/components/peering/types";
import type { OpInput } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/editor", () => ({
  CodeEditor: (p: CodeEditorProps) => (
    <textarea aria-label={p.label} value={p.value} onChange={(e) => p.onChange(e.target.value)} />
  ),
}));

const at = "2026-12-01T10:00:00Z";
const PERMS = [
  "integrations:read",
  "integrations:write",
  "analytics:read",
  "insights:read",
  "events:read",
];
const ORG_PERMS = [...PERMS, "shares:read", "shares:admin", "instance:admin"];
const KEY = "ket_shr_0123456789abcdef";

const share = (over: Partial<KetShare> = {}): KetShare => ({
  id: "shr_1",
  org_id: "org_acme",
  name: "Partner",
  description: null,
  status: "active",
  projects: "*",
  envs: ["env_production"],
  data_kinds: ["events", "flags"],
  row_filters: { events: 'event == "buy"' },
  mode: "read",
  ops: null,
  allow_destructive: false,
  push: {},
  pii: "masked",
  sql: false,
  limits: {
    requests_per_min: 600,
    concurrent_queries: 4,
    export_rows_per_min: 1_000_000,
    push_events_per_s: 5000,
  },
  ip_allow: [],
  expires_at: null,
  peer: null,
  key: { id: "key_1", display_prefix: "ket_shr_0123", created_at: at, rotating: false },
  last_used_at: null,
  revoked_at: null,
  created_at: at,
  updated_at: at,
  ...over,
});

const wanted = {
  projects: ["app"],
  envs: ["production"],
  data_kinds: ["events", "traces"],
  mode: "read_write" as const,
  ops: null,
  push: ["events"],
  duration_s: null,
};

const request = (over: Partial<PeeringRequest> = {}): PeeringRequest => ({
  id: "prq_1",
  status: "pending",
  code: "KET-7F3K-9QXT-92XB",
  requester: {
    instance_id: "ins_a",
    name: "Partner Ket",
    url: "https://ket.partner.example",
    ket_version: "1.4.0",
    ip: "203.0.113.7",
  },
  requested: wanted,
  reason: null,
  share_id: null,
  expires_at: at,
  decided_at: null,
  created_at: at,
  ...over,
});

const pairing = (over: Partial<Pairing> = {}): Pairing => ({
  id: "prg_1",
  status: "pending",
  code: "KET-7F3K-9QXT-92XB",
  name: "ket-partner-example",
  remote: { url: "https://ket.partner.example", name: "Partner Ket", instance_id: null },
  requested: wanted,
  integration_id: null,
  error: null,
  expires_at: at,
  created_at: at,
  ...over,
});

const peer = (over: Partial<Peer> = {}): Peer => ({
  integration_id: "int_ket",
  instance_id: "ins_remote_aaaaaa",
  name: "Partner Ket",
  ket_version: "1.4.0",
  peering_protocol: 1,
  api_version: "2026-11",
  analytics_backend: "clickhouse",
  share: { data_kinds: ["events", "traces"], mode: "read_write", push: ["events"], pii: "masked" },
  limits: { requests_per_min: 600 },
  environments: [{ id: "env_r1", slug: "production", project_slug: "shop" }],
  kinds_unsupported: [],
  seen_instance_id: null,
  pinned_at: at,
  last_handshake_at: at,
  schemas_at: at,
  error_code: null,
  error: null,
  ...over,
});

const install = {
  id: "int_ket",
  scope: "env",
  env_id: "env_production",
  kind: "ket",
  name: "partner",
  provides: ["ket_peer", "otel_federated", "telemetry_sink"],
  config: { url: "https://ket.partner.example" },
  enabled: true,
  status: "ok",
  env_overrides: [],
};

const ketKind = {
  kind: "ket",
  title: "Ket",
  category: "observability",
  description: "Another Ket",
  capabilities: ["ket_peer"],
  config_schema: {
    type: "object",
    properties: {
      url: { type: "string", title: "URL" },
      share_key: { type: "string", title: "Share key", writeOnly: true },
      sync: { type: "array", title: "Copy data here", items: { type: "object" } },
    },
    required: ["url", "share_key"],
  },
  syncs: true,
};

function api(ops: Record<string, unknown> = {}) {
  const m = me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")], PERMS)], "owner"),
        permissions: ORG_PERMS,
      },
    ],
  });
  return mockApi({
    requests: signedIn(m),
    ops: {
      "ket_shares.list": () => ({ shares: [], next: null }),
      "ket_shares.preview": (i: OpInput) => ({
        ops: [],
        next: null,
        allowed_count: 0,
        variables: { events: { event: "string" } },
        filter_errors: {},
        sample: i.sample
          ? {
              data_kind: "events",
              checked: 3,
              passed: 1,
              rows: [
                { passes: true, row: { event: "buy" } },
                { passes: false, row: { event: "view" } },
              ],
            }
          : null,
      }),
      "peering_requests.list": () => ({ requests: [], next: null }),
      "peering_settings.get": () => ({ requests: "window", window_until: at, window_s: 1800 }),
      "integrations.kinds": () => ({ kinds: [ketKind] }),
      "integrations.list": () => ({ integrations: [], next: null }),
      "integrations.get": () => install,
      "integration_runs.list": () => ({ runs: [], next: null }),
      "connectors.list": () => ({ connectors: [], next: null }),
      "ket_peers.pairings": () => ({ pairings: [], next: null }),
      "ket_peers.ops": () => ({ peer: peer(), ops: [], next: null }),
      ...ops,
    },
  });
}
const last = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as Record<string, unknown> | undefined;

describe("share input", () => {
  it("round-trips a share and drops what no longer applies", () => {
    expect(shareInput(draftOfShare(share()))).toMatchObject({
      projects: "*",
      envs: ["env_production"],
      row_filters: { events: 'event == "buy"' },
      limits: {},
      expires_at: null,
    });
    // a filter of a kind that is not shared, and destructive Ops without write access
    expect(
      shareInput({
        ...emptyShare(),
        kinds: ["flags"],
        filters: { events: "true" },
        destructive: true,
        expires: "2027-01-31",
      }),
    ).toMatchObject({
      row_filters: {},
      allow_destructive: false,
      expires_at: "2027-01-31T23:59:59Z",
    });
  });
});

describe("shares", () => {
  it("creates a share with a tested filter and shows its key once", async () => {
    const a = api({
      "ket_shares.create": (i: OpInput) => ({ share: share({ name: String(i.name) }), key: KEY }),
    });
    const r = renderRoute("/acme/settings/ket-shares", { api: a });
    await r.user.click(await r.findByRole("button", { name: "New share" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.type(sheet.getByRole("textbox", { name: "Name" }), "Partner");
    await r.user.click(sheet.getByRole("button", { name: "Add Events filter" }));
    fireEvent.change(await sheet.findByRole("textbox", { name: "Events where" }), {
      target: { value: 'event == "buy"' },
    });
    await r.user.click(sheet.getByRole("button", { name: "Test filter" }));
    expect(await sheet.findByText("1 of the newest 3 rows pass")).toBeTruthy();
    expect(sheet.getByText("Left out")).toBeTruthy();
    await r.user.click(sheet.getByRole("button", { name: "Create share" }));
    expect(await r.findByText(KEY)).toBeTruthy();
    expect(last(a, "ket_shares.create")).toMatchObject({
      org_id: "org_acme",
      name: "Partner",
      data_kinds: ["events"],
      row_filters: { events: 'event == "buy"' },
      mode: "read",
      pii: "masked",
    });
  });

  it("leaves the end of a share alone when something else is edited", async () => {
    const ending = share({ expires_at: "2999-01-31T10:00:00Z" });
    const a = api({
      "ket_shares.list": () => ({ shares: [ending], next: null }),
      "ket_shares.get": () => ({ share: ending, allowed_ops: [] }),
      "ket_shares.usage": () => ({
        since: at,
        total: { calls: 0, errors: 0 },
        series: [],
        ops: [],
        truncated: false,
      }),
      "ket_shares.update": () => ending,
    });
    const r = renderRoute("/acme/settings/ket-shares/shr_1", { api: a });
    await r.user.click(await r.findByRole("button", { name: "Edit share" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.type(sheet.getByRole("textbox", { name: "Name" }), " 2");
    await r.user.click(sheet.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(last(a, "ket_shares.update")).toMatchObject({ name: "Partner 2" }));
    expect(last(a, "ket_shares.update")).not.toHaveProperty("expires_at");
  });

  it("revokes only after its name is typed", async () => {
    const a = api({
      "ket_shares.get": () => ({ share: share(), allowed_ops: ["flags.list"] }),
      "ket_shares.usage": () => ({
        since: at,
        total: { calls: 0, errors: 0 },
        series: [],
        ops: [],
        truncated: false,
      }),
      "ket_shares.revoke": () => share({ status: "revoked" }),
    });
    const r = renderRoute("/acme/settings/ket-shares/shr_1", { api: a });
    await r.findByRole("heading", { level: 1, name: "Partner" });
    await r.user.click(r.getByRole("button", { name: "More actions" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Revoke share" }));
    const dialog = within(await r.findByRole("alertdialog"));
    expect(dialog.getByRole("button", { name: "Revoke share" }).hasAttribute("disabled")).toBe(
      true,
    );
    await r.user.type(dialog.getByRole("textbox"), "Partner");
    await r.user.click(dialog.getByRole("button", { name: "Revoke share" }));
    await waitFor(() =>
      expect(last(a, "ket_shares.revoke")).toEqual({ org_id: "org_acme", share_id: "shr_1" }),
    );
  });
});

describe("pairing, the approving side", () => {
  it("approves less than asked, only with the end of the code", async () => {
    const a = api({
      "peering_requests.list": (i: OpInput) => ({
        requests: i.status === "pending" ? [request()] : [],
        next: null,
      }),
      "peering_requests.get": () => ({
        request: request(),
        in_org: { projects: ["prj_app"], envs: ["env_production"], unknown: [] },
      }),
      "peering_requests.approve": () => ({
        request: request({ status: "approved" }),
        share: share(),
      }),
    });
    const r = renderRoute("/acme/settings/ket-shares/requests", { api: a });
    // the end of the code is never on this screen
    expect(await r.findByRole("img", { name: "Pairing code, the end hidden" })).toBeTruthy();
    expect(document.body.textContent).not.toContain("92XB");
    await r.user.click(r.getByRole("button", { name: "Review" }));
    const sheet = within(await r.findByRole("dialog"));
    const approve = sheet.getByRole("button", { name: "Approve" });
    await r.user.type(sheet.getByRole("textbox", { name: "End of the code" }), "AAAA");
    expect(sheet.getByText(/not the code of this request/)).toBeTruthy();
    expect(approve.hasAttribute("disabled")).toBe(true);
    await r.user.clear(sheet.getByRole("textbox", { name: "End of the code" }));
    await r.user.type(sheet.getByRole("textbox", { name: "End of the code" }), "92xb");
    // strike out traces and writing
    await r.user.click(sheet.getByRole("button", { name: "Traces" }));
    await r.user.click(sheet.getByRole("button", { name: "Write" }));
    await waitFor(() => expect(approve.hasAttribute("disabled")).toBe(false));
    await r.user.click(approve);
    await waitFor(() =>
      expect(last(a, "peering_requests.approve")).toEqual({
        org_id: "org_acme",
        request_id: "prq_1",
        code: "92XB",
        data_kinds: ["events"],
        mode: "read",
        push: {},
      }),
    );
  });

  it("reads O, I and L in a typed code as the digits they stand for", () => {
    expect(typedEnd("ket-7f3k-9qxt-oil2")).toBe("0112");
    expect(typedEnd("9o xb")).toBe("90XB");
  });

  it("strikes the environments of a struck-out project with it", async () => {
    const two = me({
      orgs: [
        {
          ...org(
            "acme",
            [
              project("app", [env("production", "production")], PERMS),
              project("shop", [env("live", "production")], PERMS),
            ],
            "owner",
          ),
          permissions: ORG_PERMS,
        },
      ],
    });
    const asked = request({
      requested: { ...wanted, projects: ["app", "shop"], envs: ["production", "live"] },
    });
    const a = mockApi({
      requests: signedIn(two),
      ops: {
        "peering_requests.list": (i: OpInput) => ({
          requests: i.status === "pending" ? [asked] : [],
          next: null,
        }),
        "peering_requests.get": () => ({
          request: asked,
          in_org: {
            projects: ["prj_app", "prj_shop"],
            envs: ["env_production", "env_live"],
            unknown: [],
          },
        }),
        "peering_requests.approve": () => ({ request: asked, share: share() }),
        "peering_settings.get": () => ({ requests: "window", window_until: at, window_s: 1800 }),
      },
    });
    const r = renderRoute("/acme/settings/ket-shares/requests", { api: a });
    await r.user.click(await r.findByRole("button", { name: "Review" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.type(sheet.getByRole("textbox", { name: "End of the code" }), "92xb");
    await r.user.click(await sheet.findByRole("button", { name: "SHOP" }));
    expect(sheet.getByRole("button", { name: "SHOP / Live" }).getAttribute("aria-pressed")).toBe(
      "false",
    );
    await r.user.click(sheet.getByRole("button", { name: "Approve" }));
    await waitFor(() =>
      expect(last(a, "peering_requests.approve")).toMatchObject({
        projects: ["prj_app"],
        envs: ["env_production"],
      }),
    );
  });

  it("rejects with a reason", async () => {
    const a = api({
      "peering_requests.list": (i: OpInput) => ({
        requests: i.status === "pending" ? [request()] : [],
        next: null,
      }),
      "peering_requests.reject": () => request({ status: "rejected" }),
    });
    const r = renderRoute("/acme/settings/ket-shares/requests", { api: a });
    await r.user.click(await r.findByRole("button", { name: "Reject" }));
    const dialog = within(await r.findByRole("alertdialog"));
    await r.user.type(dialog.getByRole("textbox", { name: "Reason" }), "Wrong org");
    await r.user.click(dialog.getByRole("button", { name: "Reject" }));
    await waitFor(() =>
      expect(last(a, "peering_requests.reject")).toMatchObject({ reason: "Wrong org" }),
    );
  });
});

describe("pairing, the asking side", () => {
  it("names the integration after the host and asks for lists only when given", () => {
    expect(peerName("https://ket.Partner.example:8443/x")).toBe("ket-partner-example");
    expect(
      askInput({
        url: "ket.partner.example",
        name: null,
        projects: "shop, blog",
        envs: "",
        kinds: ["events"],
        mode: "read",
        ops: "",
        push: [],
        days: "7",
      }),
    ).toEqual({
      remote_url: "https://ket.partner.example",
      name: "ket-partner-example",
      requested: {
        projects: ["shop", "blog"],
        envs: "*",
        data_kinds: ["events"],
        mode: "read",
        duration_s: 604_800,
      },
    });
  });

  it("shows the code and opens the integration once the other side approved", async () => {
    let status: Pairing["status"] = "pending";
    const a = api({
      "ket_peers.pair": () => pairing(),
      "ket_peers.pair_status": () =>
        pairing({ status, integration_id: status === "connected" ? "int_ket" : null }),
    });
    const r = renderRoute("/acme/app/production/settings/integrations", { api: a });
    await r.user.click(await r.findByRole("button", { name: "Add integration" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.click(await sheet.findByRole("button", { name: "Ket" }));
    await r.user.click(sheet.getByRole("button", { name: "Ask for access" }));
    await r.user.type(
      sheet.getByRole("textbox", { name: "Address of the other Ket" }),
      "https://ket.partner.example",
    );
    await r.user.click(sheet.getByRole("button", { name: "Send request" }));
    expect(await sheet.findByText("92XB")).toBeTruthy();
    expect(sheet.getAllByText("Waiting for approval").length).toBeGreaterThan(0);
    status = "connected";
    // the status is asked again every few seconds
    expect(await r.findByRole("tab", { name: "Queries" }, { timeout: 8000 })).toBeTruthy();
    expect(last(a, "ket_peers.pair")).toMatchObject({
      env_id: "env_production",
      name: "ket-partner-example",
      requested: { projects: "*", data_kinds: ["events"] },
    });
  }, 15_000);
});

describe("a connected Ket", () => {
  const base = "/acme/app/production/settings/integrations/int_ket";

  it("trusts a new instance only after its id is typed", async () => {
    const changed = peer({
      seen_instance_id: "ins_other_bbbbbb",
      error_code: "peer_identity_changed",
    });
    const a = api({
      "ket_peers.ops": () => ({ peer: changed, ops: [], next: null }),
      "ket_peers.handshake": () => peer(),
    });
    const r = renderRoute(base, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Trust new instance" }));
    const dialog = within(await r.findByRole("alertdialog"));
    await r.user.type(dialog.getByRole("textbox"), "bbbbbb");
    await r.user.click(dialog.getByRole("button", { name: "Trust new instance" }));
    await waitFor(() =>
      expect(last(a, "ket_peers.handshake")).toEqual({
        env_id: "env_production",
        integration: "int_ket",
        confirm_instance_id: "ins_other_bbbbbb",
      }),
    );
  });

  it("runs an Op from its schema and asks before one that writes", async () => {
    const ops = [
      {
        name: "flags.create",
        summary: "Create a flag",
        risk: "write",
        input_schema: {
          type: "object",
          properties: { key: { type: "string" } },
          required: ["key"],
        },
      },
    ];
    const a = api({
      "ket_peers.ops": () => ({ peer: peer(), ops, next: null }),
      "ket_peers.op": () => ({ result: { id: "flg_1" } }),
    });
    const r = renderRoute(`${base}?tab=ops`, { api: a });
    await r.user.click(await r.findByRole("button", { name: "flags.create" }));
    const sheet = within(await r.findByRole("dialog"));
    await r.user.type(await sheet.findByRole("textbox", { name: "key" }), "beta");
    await r.user.click(sheet.getByRole("button", { name: "Run" }));
    expect(last(a, "ket_peers.op")).toBeUndefined();
    await r.user.click(
      within(await r.findByRole("alertdialog")).getByRole("button", { name: "Run" }),
    );
    await waitFor(() =>
      expect(last(a, "ket_peers.op")).toMatchObject({ op: "flags.create", input: { key: "beta" } }),
    );
    expect((await sheet.findAllByText(/flg_1/)).length).toBeGreaterThan(0);
  });

  it("copies an environment here", async () => {
    const a = api({ "integrations.update": () => install });
    const r = renderRoute(`${base}?tab=sync`, { api: a });
    await waitFor(() =>
      expect(r.getByRole("button", { name: "Copy environment" }).hasAttribute("disabled")).toBe(
        false,
      ),
    );
    await r.user.click(r.getByRole("button", { name: "Copy environment" }));
    await r.user.click(r.getByRole("button", { name: "Traces" }));
    await r.user.click(r.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(last(a, "integrations.update")).toMatchObject({
        id: "int_ket",
        config: {
          sync: [
            {
              remote_env: "shop/production",
              env_id: "env_production",
              kinds: ["events"],
              continuous: true,
            },
          ],
        },
      }),
    );
  });
});
