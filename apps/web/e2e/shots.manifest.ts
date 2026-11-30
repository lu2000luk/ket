// The screenshot harness' route manifest (DESIGN.md "Process"): each entry is a route, the area it belongs to
// (the PNG folder and the `--grep @<area>` tag) and the mocked Ops it needs, keyed by Op name like @ket/api's mock
// server (a value or a function of the input). Unmocked Ops answer 501, so a missing fixture shows as an error
// state in the PNG. Area agents add their routes here.
import type { Page } from "@playwright/test";
import { PERMISSIONS } from "../src/lib/api/ops.gen";
import { cssText, PRESETS, type Triple } from "../src/lib/theme-derive";
import { AGENT_CHANGE_SHOTS, AGENT_SHOTS } from "./agent-fixtures";

export type Fixture = unknown | ((input: Record<string, unknown>) => unknown);

/** storage for a light and a dark personal theme, as lib/theme.ts setTriple writes it */
const themes = (light: Triple, dark: Triple): Record<string, string> => ({
  "ket:theme:light": JSON.stringify(light),
  "ket:theme:light:css": cssText(light),
  "ket:theme:dark": JSON.stringify(dark),
  "ket:theme:dark:css": cssText(dark),
});

export interface Shot {
  /** the PNG name inside the area folder */
  name: string;
  area: string;
  route: string;
  ops?: Record<string, Fixture>;
  /** replaces the default signed-in member (`/me`) */
  me?: unknown;
  /** waits for this text before the screenshot (default: the page's h1) */
  waitFor?: string;
  /** localStorage entries set before the app loads (sidebar pins, rail, collapsed sections) */
  storage?: Record<string, string>;
  /** steps after the page settled, before the shot: open a menu, hover for a tooltip, toggle a picker */
  play?: (page: Page) => Promise<void>;
  /** buttons (accessible names) clicked in order once the page is loaded: open a dialog, a chip, a menu */
  click?: string[];
}

const env = (slug: string, kind: string) => ({
  id: `env_${slug}`,
  slug,
  name: slug[0].toUpperCase() + slug.slice(1),
  kind,
});
const perms = [...PERMISSIONS];

/** A member who can see everything: org acme (Acme Inc) → projects app, web → production, staging, dev. */
export const ME = {
  member: { id: "mem_1", email: "ada@example.com", name: "Ada Lovelace" },
  orgs: [
    {
      id: "org_acme",
      slug: "acme",
      name: "Acme Inc",
      role: "owner",
      permissions: perms,
      projects: ["app", "web"].map((p) => ({
        id: `prj_${p}`,
        slug: p,
        name: p === "app" ? "Mobile app" : "Marketing site",
        timezone: "Europe/Rome",
        role: null,
        permissions: perms,
        environments: [
          env("production", "production"),
          env("staging", "staging"),
          env("dev", "development"),
        ],
      })),
    },
  ],
  csrf_token: "csrf",
  session: { id: "mss_1", expires_at: "2099-01-01T00:00:00Z", sudo_until: null },
  features: {},
};

// --- deterministic data ------------------------------------------------------------------------------------------

/** A smooth, deterministic daily/hourly pattern (no randomness: screenshots compare across runs). */
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i / 2.3) + (amp / 3) * Math.cos(i / 0.9));

function buckets(input: Record<string, unknown>, interval: string) {
  const from = Date.parse(
    String(input.from ?? new Date(Date.now() - 7 * 86_400_000).toISOString()),
  );
  const to = Date.parse(String(input.to ?? new Date().toISOString()));
  const step = interval === "hour" ? 3_600_000 : 86_400_000;
  const out: string[] = [];
  for (let t = Math.ceil(from / step) * step; t < to; t += step)
    out.push(new Date(t).toISOString());
  return out;
}

/** The previous-period call of a range ends at least half an hour ago (the current one ends now). */
const isPrevious = (input: Record<string, unknown>) =>
  Date.parse(String(input.to ?? new Date().toISOString())) < Date.now() - 30 * 60_000;

const EVENTS = [
  ["$pageview", 48210, 9120],
  ["$screen", 31877, 6402],
  ["signup_started", 4120, 3980],
  ["signup_completed", 2988, 2950],
  ["checkout_started", 1874, 1402],
  ["purchase", 1210, 1055],
  ["feature_flag_called", 960, 512],
  ["search_performed_with_a_very_long_event_name_from_the_legacy_tracker", 742, 401],
  ["$exception", 318, 120],
  ["share_clicked", 77, 64],
] as const;

export const overviewOps: Record<string, Fixture> = {
  "events.volume": (input: Record<string, unknown>) => {
    if (input.interval === "total")
      return {
        rows: EVENTS.map(([event, count, users]) => ({ event, count, users, bucket: null })),
      };
    const prev = isPrevious(input);
    return {
      rows: buckets(input, String(input.interval)).map((bucket, i) => ({
        event: "$pageview",
        bucket,
        count: wave(i, prev ? 5200 : 6100, 1400),
        users: wave(i, 900, 200),
      })),
    };
  },
  "ai_spend.query": (input: Record<string, unknown>) => {
    const prev = isPrevious(input);
    return {
      period: input.period,
      timezone: "Europe/Rome",
      rows: buckets(input, String(input.period)).map((window_start, i) => ({
        window_start,
        requests: wave(i, prev ? 820 : 760, 180),
        tokens: wave(i, 410_000, 90_000),
        cost_micros: wave(i, prev ? 3_900_000 : 4_600_000, 900_000),
        group: null,
      })),
    };
  },
  "issues.list": {
    issues: [
      [
        "iss_1",
        "APP-142",
        "TypeError: Cannot read properties of undefined (reading 'items')",
        "escalating",
        1932,
      ],
      ["iss_2", "APP-139", "NetworkError when attempting to fetch resource", "regressed", 812],
      ["iss_3", "APP-101", "ANR in MainActivity.onResume", "ongoing", 233],
      ["iss_4", "APP-150", "SIGSEGV in libgfx.so at 0x7f3a", "new", 12],
    ].map(([id, short_id, title, substatus, times_seen], k) => ({
      id,
      short_id,
      title,
      status: "unresolved",
      substatus,
      level: "error",
      times_seen,
      last_seen_at: new Date(Date.now() - (k + 1) * 47 * 60_000).toISOString(),
    })),
    next: null,
  },
  "audit.list": {
    entries: [
      ["flags.toggle", "member", "checkout-v2", 12],
      ["scripts.deploy", "member", "scr_welcome_email", 64],
      ["ai_budgets.update", "agent", "bud_team", 190],
      ["keys.create", "member", "key_ios", 1440],
      ["environments.update", "system", "env_staging", 4300],
    ].map(([op, actor_kind, resource_id, mins], i) => ({
      id: `aud_${i}`,
      op,
      actor_kind,
      actor_id: "mem_1",
      resource_id,
      at: new Date(Date.now() - (mins as number) * 60_000).toISOString(),
    })),
    next: null,
  },
};

const empty = (key: string) => ({ [key]: [], next: null });

export const SHOTS: Shot[] = [
  { area: "shell", name: "overview", route: "/acme/app/production", ops: overviewOps },
  {
    area: "shell",
    name: "overview-ai-spend",
    route: "/acme/app/staging?metric=ai_spend&range=30d",
    ops: overviewOps,
  },
  {
    area: "shell",
    name: "overview-empty",
    route: "/acme/web/dev",
    ops: {
      "events.volume": { rows: [] },
      "ai_spend.query": { rows: [] },
      "issues.list": empty("issues"),
      "audit.list": empty("entries"),
    },
  },
  {
    area: "shell",
    name: "overview-error",
    route: "/acme/app/production",
    ops: { "issues.list": empty("issues"), "audit.list": empty("entries") },
  },
  {
    // pins, a nested item in a section that starts collapsed (it opens for the current page)
    area: "shell",
    name: "sidebar-pins-nested",
    route: "/acme/app/production/deploy-requests",
    storage: {
      "ket:nav:pins:mem_1:prj_app": JSON.stringify([
        { path: "/flags", label: "Flags" },
        { path: "/insights/ins_1", label: "Weekly signups by plan and country" },
      ]),
      "ket:nav:sections:mem_1": JSON.stringify({ analytics: false }),
    },
  },
  {
    area: "shell",
    name: "sidebar-rail",
    route: "/acme/app/production/flags",
    storage: { "ket:panel:sidebar": "rail" },
    ops: { "flags.list": { flags: [], next: null } },
  },
  {
    // personal themes (DESIGN.md "Color" -> "Derivation"): tinted backgrounds with their own accents
    area: "shell",
    name: "overview-paper-midnight",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: themes(PRESETS.paper, PRESETS.midnight),
  },
  {
    // the contrast input at 80
    area: "shell",
    name: "overview-high-contrast",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: themes(PRESETS["light-contrast"], PRESETS["dark-contrast"]),
  },
  { area: "shell", name: "org", route: "/acme" },
  {
    // generated glass avatars (DESIGN.md "Avatars and entity icons")
    area: "shell",
    name: "org-members",
    route: "/acme/settings/members",
    ops: {
      "members.list": {
        members: [
          {
            id: "mem_1",
            email: "ada@example.com",
            name: "Ada Lovelace",
            role: "owner",
            grants: [],
            disabled: false,
            created_at: "2026-01-04T10:00:00Z",
          },
          {
            id: "mem_2",
            email: "grace@example.com",
            name: "Grace Hopper",
            role: "admin",
            grants: [],
            disabled: false,
            created_at: "2026-03-12T10:00:00Z",
          },
          {
            id: "mem_3",
            email: "linus@example.com",
            name: null,
            role: "member",
            grants: [],
            disabled: true,
            created_at: "2026-06-01T10:00:00Z",
          },
        ],
      },
    },
  },
  { area: "shell", name: "account-profile", route: "/account/profile" },
  { area: "shell", name: "account-appearance", route: "/account/appearance" },
  {
    // a personal theme that is no preset: teal on a warm light background, amber on a green-tinted dark one
    area: "shell",
    name: "account-appearance-custom",
    route: "/account/appearance",
    storage: themes(
      { background: [0.97, 0.012, 80], accent: [0.55, 0.12, 190], contrast: 45 },
      { background: [0.22, 0.02, 150], accent: [0.75, 0.16, 70], contrast: 20 },
    ),
  },
  { area: "shell", name: "not-found", route: "/acme/nope", waitFor: "Page not found" },
  {
    area: "flags",
    name: "list",
    route: "/acme/app/production/flags",
    ops: {
      "flags.list": {
        flags: [
          { key: "checkout-v2", name: "Checkout v2", enabled: true, value_type: "boolean" },
          { key: "new-onboarding", name: "New onboarding", enabled: false, value_type: "boolean" },
          { key: "pricing-page-experiment", name: null, enabled: true, value_type: "string" },
        ],
        next: null,
      },
    },
  },
  ...AGENT_CHANGE_SHOTS,
  { area: "gallery", name: "components", route: "/spike/gallery" },
  ...AGENT_SHOTS,
  // DESIGN.md "Opinionated forms": rare fields closed as chips, then one opened
  ...[
    ["new-flag", ["New flag"]],
    ["new-flag-description", ["New flag", "Add Description"]],
    ["new-flag-permanent", ["New flag", "Add Permanent (never stale)"]],
  ].map(([name, click]) => ({
    area: "forms",
    name: name as string,
    route: "/acme/app/production/flags",
    ops: { "flags.list": { flags: [], next: null } },
    click: click as string[],
  })),
  {
    area: "forms",
    name: "new-environment",
    route: "/acme/app/production/settings/environments",
    ops: { "environments.list": { environments: [], next: null } },
    click: ["Create environment"],
  },
  // --- interaction states (DESIGN.md "Product philosophy" 3): open layers grow from their trigger ----------------
  {
    area: "interact",
    name: "menu-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: "Create new" }).click();
      await page.getByRole("menu").waitFor();
    },
  },
  {
    area: "interact",
    name: "submenu-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: /^Account menu/ }).click();
      await page.getByRole("menuitem", { name: "Presets" }).hover();
      await page.getByRole("menuitemradio", { name: "Midnight" }).waitFor();
    },
  },
  {
    area: "interact",
    name: "tooltip",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.getByRole("button", { name: "Collapse sidebar" }).hover();
      await page.locator("[data-slot=tooltip-popup]").waitFor();
    },
  },
  {
    area: "interact",
    name: "sidebar-edge-hover",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      const edge = page.getByRole("separator", { name: "Resize sidebar" });
      const box = await edge.boundingBox();
      if (box) await page.mouse.move(box.x + box.width / 2, box.y + 160);
      await page.locator("[data-slot=tooltip-popup]").waitFor();
    },
  },
  {
    area: "interact",
    name: "autocomplete-open",
    route: "/acme/app/production",
    ops: overviewOps,
    storage: { "ket:panel:sidebar": "open" },
    play: async (page) => {
      await page.keyboard.press("Control+K");
      await page.getByText("Run an Op…").click();
      await page.getByRole("combobox", { name: "Op" }).fill("flags.");
      await page.locator("[data-slot=autocomplete-popup]").waitFor();
    },
  },
  ...(["before", "after", "reopened"] as const).map(
    (step): Shot => ({
      area: "interact",
      name: `picker-${step}`,
      route: "/acme/app/production/webhooks",
      waitFor: "Add endpoint",
      ops: {
        "webhooks.list": empty("endpoints"),
        "incoming_webhooks.list": empty("endpoints"),
        "webhooks.event_types": {
          event_types: [
            ["flag.created", "A flag was created."],
            ["flag.updated", "A flag changed."],
            ["flag.deleted", "A flag was deleted."],
            ["script.deployed", "A script version went live."],
            ["issue.created", "A new crash issue."],
            [
              "issue.regressed",
              "A resolved issue came back: a new event matched its fingerprint after it was resolved, so it reopened and its alert rules ran again with the regression flag set.",
            ],
          ].map(([type, description]) => ({ type, description, subscribable: true })),
        },
      },
      play: async (page) => {
        await page.getByRole("button", { name: "Add endpoint" }).click();
        const picker = page.getByRole("combobox", { name: "Events" });
        await picker.click();
        if (step === "before") return;
        // toggle two rows low in the list: they keep their place while the picker is open
        await page.getByRole("option", { name: /script\.deployed/ }).click();
        await page.getByRole("option", { name: /issue\.regressed/ }).click();
        if (step === "after") return;
        await page.keyboard.press("Escape");
        await page.getByRole("listbox").waitFor({ state: "detached" });
        await picker.click();
        await page.getByRole("listbox").waitFor();
      },
    }),
  ),
];
