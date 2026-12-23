// Settings → Integrations → Cloudflare (#588, 28 §8, §9, §12) against the mocked API: the connect dialog in both modes,
// key rotation, "Remove from Cloudflare", and the entry points on the requests, traces and integrations pages.
import { waitFor, within } from "@testing-library/react";
import { beforeEach, describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { cloudflareOps, REQ_CF_NOLOG } from "../../e2e/shots.requests";

type Handler = (input: Record<string, unknown>) => unknown;

const PERMS = [
  "integrations:read",
  "integrations:write",
  "integrations:admin",
  "integrations:delete",
  "keys:write",
  "monitors:read",
  "monitors:write",
  "analytics:read",
];
const PAGE = "/acme/app/production/settings/integrations/cloudflare";
const SCOPE = { org_id: "org_acme", project_id: "prj_app", env_id: "env_production" };

const member = (perms: string[], orgPerms = perms) =>
  me({
    orgs: [
      {
        ...org(
          "acme",
          [project("app", [env("production", "production"), env("staging", "staging")], perms)],
          "owner",
        ),
        permissions: orgPerms,
      },
    ],
  });

const api = (ops: Partial<Record<OpName, Handler>>, perms = PERMS, orgPerms = perms) =>
  mockApi({ requests: signedIn(member(perms, orgPerms)), ops });
const opCalls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

const destination = (signal: "traces" | "logs", over: Record<string, unknown> = {}) => ({
  id: `cfd_${signal}`,
  env_id: "env_production",
  name: `ket-production-${signal}`,
  signal,
  mode: "paste",
  endpoint: `https://ket.example.com/v1/${signal}`,
  key_prefix: "ket_sk_4fQ2x",
  key_live: true,
  verified_at: null as string | null,
  last_delivery_at: null,
  sample_ratio: 1,
  items_per_min: 200000,
  items_per_min_default: true,
  silence_after_s: 1800,
  silence_after_s_default: true,
  service_map: {},
  delivery: { state: "waiting", reason: null, checklist: [] },
  cloudflare: { workers: [] },
  counters: { items: 0, bytes: 0 },
  updated_at: "2027-02-01T10:00:00Z",
  ...over,
});

const guide = (i: Record<string, unknown>) => ({
  destinations: ["traces", "logs"].map((s) => ({ name: `ket-production-${s}`, signal: s })),
  wrangler_toml: `[observability]\nenabled = true\n[observability.traces]\ndestinations = ["ket-production-traces"]\npersist = ${i.persist === true}\n`,
  wrangler_jsonc: '{ "observability": { "enabled": true } }\n',
  dashboard_url: "https://dash.cloudflare.com/?to=/:account/observability/destinations",
  token_url: "https://dash.cloudflare.com/profile/api-tokens",
  pricing_url: "https://developers.cloudflare.com/observability/pricing/",
  notes: ["Deploy the worker after the change."],
});

const CONNECTION = {
  id: "int_cf",
  org_id: "org_acme",
  env_id: "env_production",
  name: "cloudflare",
  status: "ok",
  token_kind: "account",
  token_set: true,
  account_ids: ["acc1"],
  rate_limit: { remaining: 1100 },
  last_check_at: "2027-02-01T10:00:00Z",
};
const INSTALL = {
  id: "int_cf",
  kind: "cloudflare",
  name: "cloudflare",
  scope: "org",
  config: { account_ids: ["acc1"] },
};
const CHECK = {
  kind: "account",
  accounts: [{ id: "acc1", name: "Acme" }],
  zones: [{ id: "z1", name: "example.com", account_id: "acc1" }],
  can: {
    destinations_read: true,
    destinations_write: null,
    scripts_read: true,
    scripts_write: null,
    analytics_read: false,
    logpush_read: true,
    logpush_write: null,
    zone_logpush_read: null,
    zone_logpush_write: null,
  },
  missing: [{ feature: "analytics_read", permission: "Account · Account Analytics · Read" }],
  not_checked: [{ feature: "zone_logpush_read", reason: "The token sees no zone" }],
  expires_at: null,
  truncated: false,
};

beforeEach(() => localStorage.clear());

describe("copy and paste", () => {
  it("makes the destinations, shows each value in Cloudflare's order and the first delivery", async () => {
    let made: ReturnType<typeof destination>[] = [];
    const a = api({
      "integrations.list": () => ({ integrations: [], next: null }),
      "cloudflare_destinations.guide": guide,
      "cloudflare_destinations.list": () => ({ destinations: made, unmanaged: null, next: null }),
      "cloudflare_destinations.create": () => {
        made = [destination("traces"), destination("logs")];
        return {
          destinations: made.map((d) => ({ ...d, header: `Bearer ket_sk_secret_${d.signal}` })),
        };
      },
    });
    const r = renderRoute(PAGE, { api: a });
    await r.findByText("No Workers send data here");
    await r.user.click(await r.findByRole("button", { name: "Connect Cloudflare" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("radio", { name: /Copy and paste/ }));
    const next = within(dialog).getByRole("button", { name: "Next" });
    await waitFor(() => expect((next as HTMLButtonElement).disabled).toBe(false));
    await r.user.click(next);
    expect(await within(dialog).findByText("Bearer ket_sk_secret_traces")).toBeTruthy();
    expect(opCalls(a, "cloudflare_destinations.create")).toEqual([
      { env_id: "env_production", signals: ["traces", "logs"] },
    ]);
    const card = within(dialog).getByRole("region", { name: "ket-production-traces" });
    expect([...card.querySelectorAll("dt")].map((x) => x.textContent)).toEqual([
      "Destination Name",
      "Destination Type",
      "OTLP Endpoint",
      "Custom Header Name",
      "Custom Header Value",
    ]);
    expect(within(card).getByText("Waiting")).toBeTruthy();

    // Cloudflare's test arrives while the dialog is open: the poll finds it
    made = made.map((d) => ({ ...d, verified_at: "2027-02-01T10:01:00Z" }));
    await waitFor(() => expect(within(card).getByText("Connected")).toBeTruthy(), {
      timeout: 5000,
    });

    await r.user.click(within(dialog).getByRole("button", { name: "Next" }));
    const config = await within(dialog).findByRole("figure", { name: "wrangler.toml" });
    expect(config.textContent).toContain("persist = false");
    await r.user.click(within(dialog).getByRole("checkbox", { name: "Store in Cloudflare too" }));
    await waitFor(() => expect(config.textContent).toContain("persist = true"));
    await r.user.click(within(dialog).getByRole("button", { name: "wrangler.jsonc" }));
    expect(
      (await within(dialog).findByRole("figure", { name: "wrangler.jsonc" })).textContent,
    ).toContain("observability");
    await r.user.click(within(dialog).getByRole("button", { name: "Done" }));
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
  });

  it("goes on with destinations that exist and rotates a key whose value is gone", async () => {
    const a = api({
      "integrations.list": () => ({ integrations: [], next: null }),
      "cloudflare_destinations.guide": guide,
      "cloudflare_destinations.list": () => ({
        destinations: [destination("traces"), destination("logs")],
        next: null,
      }),
      "cloudflare_destinations.rotate_key": () => ({
        ...destination("traces"),
        header: "Bearer ket_sk_rotated",
      }),
    });
    const r = renderRoute(PAGE, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Connect Cloudflare" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("radio", { name: /Copy and paste/ }));
    await within(dialog).findByText("Goes on with ket-production-traces, ket-production-logs");
    await r.user.click(within(dialog).getByRole("button", { name: "Next" }));
    await r.user.click(
      await within(dialog).findByRole("button", { name: "New key for ket-production-traces" }),
    );
    const confirm = await r.findByRole("alertdialog");
    expect(opCalls(a, "cloudflare_destinations.rotate_key")).toEqual([]);
    await r.user.click(within(confirm).getByRole("button", { name: "New key" }));
    expect(await r.findByText("Bearer ket_sk_rotated")).toBeTruthy();
    expect(opCalls(a, "cloudflare_destinations.rotate_key")).toEqual([
      { env_id: "env_production", id: "cfd_traces" },
    ]);
    expect(opCalls(a, "cloudflare_destinations.create")).toEqual([]);
  });
});

describe("API token", () => {
  const worker = (script: string, state = "off") => ({
    account_id: "acc1",
    script,
    state,
    managed: state === "exporting",
    traces: { enabled: state === "exporting", destinations: [], other_destinations: [] },
    logs: { enabled: state === "exporting", destinations: [], other_destinations: [] },
  });

  it("checks the token, connects, turns Workers on after a preview, makes jobs once and tracks", async () => {
    let connected = false;
    let made: ReturnType<typeof destination>[] = [];
    let refused = true;
    const a = api({
      "integrations.list": () => ({ integrations: connected ? [INSTALL] : [], next: null }),
      "cloudflare_destinations.guide": guide,
      "cloudflare_destinations.list": () => ({ destinations: made, unmanaged: [], next: null }),
      "cloudflare.token_check": (i) => {
        if (i.token === "global-key")
          throw new ApiError(422, "invalid_input", "This is the Global API Key.", {
            reason: "global_api_key",
          });
        return CHECK;
      },
      "cloudflare.connect": () => {
        connected = true;
        return { connection: CONNECTION, check: CHECK };
      },
      "cloudflare_destinations.create": () => {
        made = (["traces", "logs"] as const).map((s) =>
          destination(s, { mode: "api", integration_id: "int_cf", account_id: "acc1" }),
        );
        return { destinations: made };
      },
      "cloudflare_workers.list": () => ({
        workers: [worker("shop-api"), worker("shop-cron", "exporting"), worker("old", "gone")],
        next: null,
      }),
      "cloudflare_workers.enable": (i) => ({
        workers: (i.scripts as string[]).map((script) => ({
          account_id: "acc1",
          script,
          ok: true,
          changed: true,
          error: null,
          diff_toml: '+destinations = ["ket-production-traces"]',
          diff_jsonc: "+ jsonc",
          wrangler_toml: "[observability]",
          wrangler_jsonc: "{}",
        })),
      }),
      "cloudflare_logpush.list": () => ({ jobs: [], unmanaged: null, next: null }),
      "cloudflare_zones.list": () => ({ zones: CHECK.zones, truncated: false, next: null }),
      "cloudflare_logpush.create": () => {
        if (refused) {
          refused = false;
          throw new ApiError(422, "invalid_input", "Cloudflare could not upload its test file.");
        }
        return { job: { id: "cfl_1" }, destination_conf: null, curl: null };
      },
      "cloudflare_metrics.streams": () => ({ workers: [], streams: [], zones: [] }),
      "cloudflare_workers.track": (i) => ({ script: i.script }),
      "cloudflare.status": () => ({
        connection: CONNECTION,
        destinations: made,
        logpush_jobs: [],
        workers: [],
      }),
    });
    const r = renderRoute(PAGE, { api: a });
    await r.findByText("No Workers send data here");
    await r.user.click(await r.findByRole("button", { name: "Connect Cloudflare" }));
    const dialog = await r.findByRole("dialog");
    const d = within(dialog);
    const token = await d.findByLabelText("API token", { selector: "input[type=password]" });
    expect(d.getByText("Account · Workers Observability · Edit")).toBeTruthy();

    await r.user.type(token, "global-key");
    await r.user.click(d.getByRole("button", { name: "Check token" }));
    expect(await d.findByText("This is the Global API Key.")).toBeTruthy();

    await r.user.clear(token);
    await r.user.type(token, "cf-token-1234567890");
    await r.user.click(d.getByRole("button", { name: "Check token" }));
    const can = await d.findByRole("list", { name: "Check token" });
    expect(within(can).getByText("Add Account · Account Analytics · Read")).toBeTruthy();
    expect(within(can).getByText("The token sees no zone")).toBeTruthy();
    await r.user.click(d.getByRole("button", { name: "Connect" }));
    await waitFor(() =>
      expect(opCalls(a, "cloudflare.connect")).toEqual([
        {
          org_id: "org_acme",
          token: "cf-token-1234567890",
          account_ids: ["acc1"],
          env_id: "env_production",
        },
      ]),
    );

    // destinations
    const create = await d.findByRole("button", { name: "Create destinations" });
    await waitFor(() => expect((create as HTMLButtonElement).disabled).toBe(false));
    await r.user.click(create);

    // Workers: nothing changes before the preview was seen
    await r.user.click(await d.findByRole("checkbox", { name: "shop-api" }));
    expect(d.queryByText("old")).toBeNull();
    await r.user.click(d.getByRole("button", { name: "Preview changes" }));
    expect(await d.findByText('+destinations = ["ket-production-traces"]')).toBeTruthy();
    const enable = opCalls(a, "cloudflare_workers.enable") as Record<string, unknown>[];
    expect(enable).toHaveLength(1);
    expect(enable[0]).toMatchObject({ scripts: ["shop-api"], dry_run: true, account_id: "acc1" });
    await r.user.click(d.getByRole("button", { name: "Turn on for 1 Worker" }));
    await d.findByText(/Commit these lines/);
    expect(
      (opCalls(a, "cloudflare_workers.enable")[1] as Record<string, unknown>).dry_run,
    ).toBeUndefined();
    await r.user.click(d.getByRole("button", { name: "Next" }));

    // Logpush: a refused job stays with its reason, and only it runs again
    await r.user.click(await d.findByRole("checkbox", { name: /Workers trace events/ }));
    await r.user.click(await d.findByRole("button", { name: "Create 1 job" }));
    expect(await d.findByText("Cloudflare could not upload its test file.")).toBeTruthy();
    await r.user.click(d.getByRole("button", { name: "Retry" }));
    // metrics: the Worker just turned on is checked
    await waitFor(() =>
      expect(
        (d.getByRole("checkbox", { name: "shop-api" }) as HTMLElement).getAttribute("aria-checked"),
      ).toBe("true"),
    );
    expect(opCalls(a, "cloudflare_logpush.create")).toHaveLength(2);
    await r.user.click(d.getByRole("button", { name: "Track metrics" }));
    await d.findByText("The first data can take several minutes after a deploy.");
    expect(opCalls(a, "cloudflare_workers.track")).toEqual([
      {
        org_id: "org_acme",
        id: "int_cf",
        env_id: "env_production",
        account_id: "acc1",
        script: "shop-api",
      },
    ]);
  });
});

describe("the integration page", () => {
  const ops = (over: Partial<Record<OpName, Handler>> = {}) => ({
    "integrations.list": () => ({ integrations: [INSTALL], next: null }),
    "cloudflare_destinations.list": (i: Record<string, unknown>) => ({
      destinations: [
        destination("traces", {
          mode: "api",
          integration_id: "int_cf",
          last_delivery_at: "2027-02-01T10:00:00Z",
          delivery: { state: "export_removed", reason: "A deploy removed it", checklist: [] },
        }),
      ],
      unmanaged: i.integration
        ? [{ account_id: "acc1", name: "ket-old", signal: "logs", enabled: true, workers: [] }]
        : null,
      next: null,
    }),
    "cloudflare.status": () => ({
      connection: CONNECTION,
      destinations: [destination("traces", { mode: "api" })],
      logpush_jobs: [],
      workers: [{ account_id: "acc1", script: "shop-api", state: "exporting" }],
    }),
    ...over,
  });

  it("removes everything Ket created after asking, and says what is left", async () => {
    const a = api(
      ops({
        "cloudflare.remove": () => ({
          removed: [{ type: "worker", name: "shop-api" }],
          failed: [{ type: "destination", name: "ket-production-traces", error: "HTTP 503" }],
        }),
      }),
    );
    const r = renderRoute(PAGE, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Remove from Cloudflare" }));
    const confirm = await r.findByRole("alertdialog");
    expect(opCalls(a, "cloudflare.remove")).toEqual([]);
    await r.user.click(within(confirm).getByRole("button", { name: "Remove from Cloudflare" }));
    expect(await r.findByText(/1 could not be removed/)).toBeTruthy();
    expect(r.getByText(/HTTP 503/)).toBeTruthy();
    expect(opCalls(a, "cloudflare.remove")).toEqual([{ ...SCOPE, id: "int_cf" }]);
  });

  it("rotates a managed key at Cloudflare and takes over what is there", async () => {
    const a = api(
      ops({
        "cloudflare_destinations.rotate_key": () => destination("traces", { mode: "api" }),
        "cloudflare_destinations.adopt": () => destination("logs", { mode: "api" }),
      }),
    );
    const r = renderRoute(PAGE, { api: a });
    const grid = await r.findByRole("table", { name: "Destinations" });
    await r.user.click(await within(grid).findByText("ket-production-traces"));
    const sheet = await r.findByRole("dialog");
    expect(within(sheet).getByText("A deploy removed it")).toBeTruthy();
    await r.user.click(within(sheet).getByRole("button", { name: "New key" }));
    const confirm = await r.findByRole("alertdialog");
    expect(within(confirm).getByText(/Ket writes the new key at Cloudflare/)).toBeTruthy();
    await r.user.click(within(confirm).getByRole("button", { name: "New key" }));
    expect(await r.findByText("New key in use at Cloudflare")).toBeTruthy();
    await r.user.keyboard("{Escape}");

    await r.user.click(await r.findByRole("button", { name: "Take over ket-old" }));
    await r.user.click(
      within(await r.findByRole("alertdialog")).getByRole("button", { name: "Take over" }),
    );
    await waitFor(() =>
      expect(opCalls(a, "cloudflare_destinations.adopt")).toEqual([
        {
          env_id: "env_production",
          integration: "int_cf",
          name: "ket-old",
          account_id: "acc1",
        },
      ]),
    );
  });
});

describe("steps and tabs", () => {
  const disabled = (e: HTMLElement) => (e as HTMLButtonElement).disabled;
  const connected = (over: Partial<Record<OpName, Handler>> = {}) => ({
    "integrations.list": () => ({ integrations: [INSTALL], next: null }),
    "cloudflare_logpush.list": () => ({ jobs: [], unmanaged: null, next: null }),
    "cloudflare_logpush.guide": () => ({ notes: [], fields: [], scopes: ["zone", "account"] }),
    "cloudflare_zones.list": () => ({ zones: CHECK.zones, truncated: false, next: null }),
    "cloudflare_metrics.streams": () => ({ workers: [], streams: [], zones: [] }),
    ...over,
  });

  it("New job stays open until every refused job went through, and leads back from by hand", async () => {
    const refused = new Set(["workers_trace_events", "audit_logs_v2"]);
    let release: () => void = () => {};
    const a = api(
      connected({
        "cloudflare_logpush.create": async (i) => {
          if (refused.delete(String(i.dataset)))
            throw new ApiError(422, "invalid_input", `Refused ${i.dataset}`);
          await new Promise<void>((r) => {
            release = r;
          });
          return { job: { id: "cfl_1" }, destination_conf: null, curl: null };
        },
      }),
    );
    const r = renderRoute(`${PAGE}/logpush`, { api: a });
    await r.user.click((await r.findAllByRole("button", { name: "New job" }))[0]);
    const d = within(await r.findByRole("dialog"));
    await r.user.click(await d.findByRole("button", { name: "Create by hand" }));
    expect(await d.findByLabelText("Zone ID")).toBeTruthy();
    await r.user.click(d.getByRole("button", { name: "Back" }));
    await r.user.click(await d.findByRole("checkbox", { name: /Workers trace events/ }));
    await r.user.click(d.getByRole("checkbox", { name: /Audit logs/ }));
    await r.user.click(await d.findByRole("button", { name: "Create 2 jobs" }));
    expect(await d.findByText("Refused audit_logs_v2")).toBeTruthy();

    await r.user.click(d.getAllByRole("button", { name: "Retry" })[0]);
    const back = d.getByRole("button", { name: "Create by hand" });
    await waitFor(() => expect(disabled(back)).toBe(true));
    release();
    await waitFor(() => expect(disabled(back)).toBe(false));
    // the other one is still refused: the dialog stays with its reason
    expect(d.getByText("Refused audit_logs_v2")).toBeTruthy();
    await r.user.click(d.getByRole("button", { name: "Retry" }));
    await waitFor(() => expect(opCalls(a, "cloudflare_logpush.create")).toHaveLength(4));
    release();
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
  });

  it("two quick traffic switches both hold", async () => {
    let zones: string[] = [];
    const a = api(
      connected({
        "integrations.list": () => ({
          integrations: [{ ...INSTALL, config: { account_ids: ["acc1"], traffic_zones: zones } }],
          next: null,
        }),
        "cloudflare_zones.list": () => ({
          zones: ["a", "b"].map((id) => ({ id, name: `${id}.com`, account_id: "acc1" })),
          truncated: false,
          next: null,
        }),
        "integrations.update": (i) => {
          zones = (i.config as { traffic_zones: string[] }).traffic_zones;
          return {};
        },
      }),
    );
    const r = renderRoute(`${PAGE}/zones`, { api: a });
    const zone = (n: string) => r.getByRole("switch", { name: `Traffic metrics of ${n}.com` });
    await r.findByRole("switch", { name: "Traffic metrics of a.com" });
    await r.user.click(zone("a"));
    expect(zone("a").getAttribute("aria-checked")).toBe("true");
    await r.user.click(zone("b"));
    await waitFor(() => expect(opCalls(a, "integrations.update")).toHaveLength(2));
    expect(zones).toEqual(["a", "b"]);
    expect(zone("a").getAttribute("aria-checked")).toBe("true");
    expect(zone("b").getAttribute("aria-checked")).toBe("true");
  });

  it("a share out of range blocks the destinations", async () => {
    const a = api(
      connected({
        "cloudflare_destinations.guide": guide,
        "cloudflare_destinations.list": () => ({ destinations: [], unmanaged: [], next: null }),
        "cloudflare.status": () => ({ connection: CONNECTION }),
      }),
    );
    const r = renderRoute(PAGE, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Create destinations" }));
    const d = within(await r.findByRole("dialog"));
    await r.user.click(await d.findByRole("button", { name: /Share Ket keeps/ }));
    const share = d.getByRole("spinbutton");
    const create = d.getByRole("button", { name: "Create destinations" });
    await r.user.type(share, "150");
    expect(share.getAttribute("aria-invalid")).toBe("true");
    expect(disabled(create)).toBe(true);
    await r.user.clear(share);
    await r.user.type(share, "50");
    expect(disabled(create)).toBe(false);
  });

  it("a project admin gets no action on what an org connection manages, but on pasted ones", async () => {
    const a = api(
      connected({
        "cloudflare_destinations.list": () => ({
          destinations: [
            destination("traces", { mode: "api", integration_id: "int_cf" }),
            destination("logs", { mode: "tail", integration_id: null }),
          ],
          next: null,
        }),
        "cloudflare.status": () => ({ connection: CONNECTION }),
      }),
      PERMS,
      [],
    );
    const r = renderRoute(PAGE, { api: a });
    const grid = await r.findByRole("table", { name: "Destinations" });
    await r.user.click(await within(grid).findByText("ket-production-traces"));
    expect(
      within(await r.findByRole("dialog")).queryByRole("button", { name: "New key" }),
    ).toBeNull();
    await r.user.keyboard("{Escape}");
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
    await r.user.click(within(grid).getByText("ket-production-logs"));
    expect(
      await within(await r.findByRole("dialog")).findByRole("button", { name: "New key" }),
    ).toBeTruthy();
    // what is at Cloudflare is read through the connection, which this role may not use
    expect(
      opCalls(a, "cloudflare_destinations.list").some(
        (i) => (i as { integration?: string }).integration,
      ),
    ).toBe(false);
  });

  it("a developer can track a Worker, and not set up a Tail Worker", async () => {
    const a = api(
      connected({
        "cloudflare_workers.list": (i) => ({
          workers: i.state ? [] : [{ account_id: "acc1", script: "shop-api", state: "off" }],
          next: null,
        }),
        "cloudflare_workers.track": () => ({ script: "shop-api" }),
      }),
      ["integrations:read", "integrations:write", "monitors:read", "monitors:write"],
      [],
    );
    const r = renderRoute(`${PAGE}/workers`, { api: a });
    const row = (await r.findByText("shop-api")).closest("tr") as HTMLElement;
    expect(r.queryByRole("button", { name: "Tail Worker" })).toBeNull();
    await r.user.pointer({ target: row, keys: "[MouseRight]" });
    expect(r.queryByRole("menuitem", { name: /export/ })).toBeNull();
    await r.user.click(await r.findByRole("menuitem", { name: "Track metrics" }));
    await waitFor(() => expect(opCalls(a, "cloudflare_workers.track")).toHaveLength(1));
  });

  it("more than 50 Workers for a Tail Worker says how many to remove", async () => {
    const a = api(connected({ "cloudflare_workers.list": () => ({ workers: [], next: null }) }));
    const r = renderRoute(`${PAGE}/workers`, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Tail Worker" }));
    const d = within(await r.findByRole("dialog"));
    await r.user.click(d.getByLabelText("Workers"));
    await r.user.paste(Array.from({ length: 53 }, (_, i) => `w${i}`).join(" "));
    expect(d.getByText("At most 50 Workers. Remove 3.")).toBeTruthy();
    expect(disabled(d.getByRole("button", { name: "Create" }))).toBe(true);
  });
});

describe("ways in", () => {
  const request = (edge_kind: string | null) => ({
    request_id: "req_1",
    ts: "2027-02-01T10:00:00Z",
    method: "GET",
    path: "/",
    status: 200,
    duration_us: 1000,
    edge_kind,
    links: [],
  });
  const ops = (kind: string | null, over: Partial<Record<OpName, Handler>> = {}) => ({
    "request_traces.list": () => ({ requests: [request(kind)], next: null }),
    "railway_edge.list": () => ({ logs: [], next: null }),
    "cloudflare_destinations.list": () => ({ destinations: [], next: null }),
    "cloudflare_logpush.list": () => ({ jobs: [], next: null }),
    ...over,
  });

  it("the requests page offers it when requests come through Cloudflare, until dismissed", async () => {
    const a = api(ops("cloudflare"));
    const r = renderRoute("/acme/app/production/requests", { api: a });
    const hint = await r.findByRole("complementary", { name: "Cloudflare" });
    await r.user.click(within(hint).getByRole("button", { name: "Dismiss" }));
    expect(r.queryByRole("complementary", { name: "Cloudflare" })).toBeNull();
    r.unmount();
    const again = renderRoute("/acme/app/production/requests", { api: api(ops("cloudflare")) });
    await again.findByRole("table", { name: "Requests" });
    expect(again.queryByRole("complementary", { name: "Cloudflare" })).toBeNull();
  });

  it("asks nothing about Cloudflare otherwise, nor for a role that cannot connect it", async () => {
    for (const a of [api(ops(null)), api(ops("cloudflare"), ["analytics:read"])]) {
      const r = renderRoute("/acme/app/production/requests", { api: a });
      await r.findByRole("table", { name: "Requests" });
      expect(opCalls(a, "cloudflare_destinations.list")).toEqual([]);
      expect(r.queryByRole("complementary", { name: "Cloudflare" })).toBeNull();
      r.unmount();
    }
  });

  it("a request without a row from Cloudflare offers it while nothing is connected", async () => {
    const none = {
      ...cloudflareOps,
      "cloudflare_destinations.list": () => ({ destinations: [], next: null }),
      "cloudflare_logpush.list": () => ({ jobs: [], next: null }),
    } as Partial<Record<OpName, Handler>>;
    const path = `/acme/app/production/requests/${REQ_CF_NOLOG}`;
    const r = renderRoute(path, { api: api(none) });
    const edge = await r.findByRole("region", { name: "Edge" });
    expect(await within(edge).findByRole("button", { name: "Connect Cloudflare" })).toBeTruthy();
    r.unmount();
    const a = api({
      ...none,
      "cloudflare_logpush.list": () => ({ jobs: [{ id: "cfl_1" }], next: null }),
    });
    const again = renderRoute(path, { api: a });
    await again.findByRole("region", { name: "Edge" });
    await waitFor(() => expect(opCalls(a, "cloudflare_logpush.list")).toHaveLength(1));
    expect(again.queryByRole("button", { name: "Connect Cloudflare" })).toBeNull();
  });

  it("an organization without an environment is told so and can make one", async () => {
    const perms = [...PERMS, "projects:admin"];
    const a = mockApi({
      requests: signedIn(
        me({
          orgs: [{ ...org("acme", [project("app", [], perms)], "owner"), permissions: perms }],
        }),
      ),
      ops: {
        "integrations.list": () => ({ integrations: [], next: null }),
        "integrations.kinds": () => ({
          kinds: [
            {
              kind: "cloudflare",
              title: "Cloudflare",
              category: "observability",
              capabilities: [],
            },
          ],
        }),
        "environments.create": () => ({ id: "env_production" }),
      },
    });
    const r = renderRoute("/acme/settings/integrations", { api: a });
    await r.user.click((await r.findAllByRole("button", { name: /^Add/ }))[0]);
    const sheet = await r.findByRole("dialog");
    await r.user.click(await within(sheet).findByRole("button", { name: /Cloudflare/ }));
    expect(await r.findByText("No environment yet")).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: /^Create Production in / }));
    await waitFor(() =>
      expect(opCalls(a, "environments.create")).toEqual([
        { project_id: "prj_app", name: "Production", slug: "production", kind: "production" },
      ]),
    );
  });

  it("the kinds catalog opens the dialog in place of the kind's form", async () => {
    const a = api({
      "integrations.list": () => ({ integrations: [], next: null }),
      "integrations.kinds": () => ({
        kinds: [
          { kind: "cloudflare", title: "Cloudflare", category: "observability", capabilities: [] },
        ],
      }),
      "cloudflare_destinations.list": () => ({ destinations: [], next: null }),
      "cloudflare_destinations.guide": guide,
    });
    const r = renderRoute("/acme/app/production/settings/integrations", { api: a });
    await r.user.click((await r.findAllByRole("button", { name: /^Add/ }))[0]);
    const sheet = await r.findByRole("dialog");
    await r.user.click(await within(sheet).findByRole("button", { name: /Cloudflare/ }));
    expect(await r.findByRole("heading", { name: "Connect Cloudflare" })).toBeTruthy();
  });
});
