// Screenshot fixtures of chart annotations (22 §22, area `annotations`): a month of deploys, flag changes, an incident,
// a broadcast and notes on an insight and a dashboard, the pinned cards, the form, the toggle, the list with a
// selection, the settings and the Grafana sync.
import type { Page } from "@playwright/test";
import type { Annotation } from "../src/lib/annotations";
import { insightsOps } from "./shots.insights";
import { INTEGRATION_SHOTS } from "./shots.integrations";
import type { Fixture, Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const DAY = 86_400_000;
const midnight = Math.floor(Date.now() / DAY) * DAY;
const at = (days: number) => new Date(midnight - days * DAY).toISOString();

let n = 0;
const ann = (days: number, text: string, over: Partial<Annotation> = {}): Annotation => ({
  id: `ann_0${String(++n).padStart(2, "0")}`,
  project_id: "prj_app",
  env_id: "env_production",
  scope: "project",
  scope_id: null,
  starts_at: at(days),
  ends_at: null,
  open: false,
  text,
  kind: "manual",
  source: "member",
  source_ref: null,
  tags: [],
  color: "chart-1",
  url: null,
  created_by: "mem_1",
  hidden: false,
  visible: true,
  grafana: [],
  created_at: at(days),
  updated_at: at(days),
  ...over,
});
const auto = (
  kind: Annotation["kind"],
  color: string,
  tags: string[] = [],
): Partial<Annotation> => ({
  kind,
  color,
  tags,
  source: "auto",
  created_by: null,
});
const inGrafana = {
  grafana: [
    { integration_id: "int_02grafana", url: "https://grafana.acme.dev/d/app", deleted: false },
  ],
};

const ROWS = [
  ann(0.4, "Deployed 4.2.1", auto("deploy", "chart-2", ["release:4.2.1"])),
  ann(2.2, "Pricing page **A/B test** live, see [the brief](https://docs.acme.dev/pricing)", {
    tags: ["pricing"],
    ...inGrafana,
  }),
  ann(4.6, "Incident: Checkout errors above 2 %", {
    ...auto("incident", "chart-5"),
    ends_at: at(3.4),
    ...inGrafana,
  }),
  ann(
    5.1,
    "Flag new-checkout: rollout 25 % → 50 %",
    auto("flag", "chart-3", ["flag:new-checkout"]),
  ),
  ann(5.3, "Deployed 4.2.0", auto("deploy", "chart-2", ["release:4.2.0"])),
  ann(5.4, "Release 4.2.0", { ...auto("release", "chart-2", ["release:4.2.0"]), env_id: null }),
  ann(9.5, "Broadcast Winter sale (run 1)", { ...auto("broadcast", "chart-6"), ends_at: at(8.2) }),
  ann(13, "Database moved to the new node", {
    kind: "grafana",
    source: "grafana",
    color: "chart-6",
    created_by: null,
    ...inGrafana,
  }),
  ann(17.5, "Experiment onboarding-v3 concluded (shipped short)", auto("experiment", "chart-4")),
  ann(
    22,
    "Imported the old customer list, so the numbers before this day are lower than they really were",
    {
      kind: "api",
      source: "script",
      created_by: "scr_01import",
      scope: "insight",
      scope_id: "ins_signups",
    },
  ),
  ann(26.3, "Deployed 4.1.7", auto("deploy", "chart-2", ["release:4.1.7"])),
];
const HIDDEN = ann(28, "Script welcome-mail v12 deployed (canary)", {
  ...auto("script_deploy", "chart-7", ["script:welcome-mail"]),
  hidden: true,
  visible: false,
});

const KIND_DEFAULTS = {
  deploy: ["env_production"],
  release: null,
  flag: ["env_production"],
  experiment: null,
  incident: null,
  broadcast: null,
  script_deploy: ["env_production"],
  ai_routing: null,
  infra: null,
};
const ops: Record<string, Fixture> = {
  ...insightsOps,
  "members.list": { members: [{ id: "mem_1", name: "Ada Lovelace", email: "ada@example.com" }] },
  "annotations.list": (i: Record<string, unknown>) => ({
    annotations: i.include_hidden ? [...ROWS, HIDDEN] : ROWS,
    next: null,
  }),
  "annotations.settings_get": {
    kinds: Object.fromEntries(
      Object.entries(KIND_DEFAULTS).map(([k, applies_to]) => [
        k,
        k === "flag"
          ? {
              enabled: true,
              envs: ["env_production", "env_staging"],
              applies_to: ["env_production", "env_staging"],
              default: false,
            }
          : { enabled: k !== "ai_routing", envs: null, applies_to, default: true },
      ]),
    ),
    retention_days: 730,
  },
};

const lane = (page: Page) => page.getByRole("toolbar", { name: /^Annotations of/ }).first();
const pin = (name: RegExp) => async (page: Page) => {
  const icon = lane(page).getByRole("button", { name }).first();
  await icon.hover();
  await page.getByRole("dialog").waitFor();
  // a click pins what the hover opened: it stays when the pointer leaves
  await icon.click();
  await page.mouse.move(5, 5);
  await page.waitForTimeout(600);
  await page.getByRole("dialog").waitFor();
};
const shot = (
  name: string,
  route: string,
  play?: Shot["play"],
  more: Partial<Shot> = {},
): Shot => ({
  area: "annotations",
  name,
  route,
  ops,
  widths: [1280, 768],
  ...(play ? { play } : {}),
  ...more,
});
const INSIGHT = `${BASE}/insights/ins_signups`;
const DASHBOARD = `${BASE}/dashboards/dsh_growth`;

const grafana = INTEGRATION_SHOTS.find((s) => s.route.endsWith("/int_02grafana"));
const getInstall = grafana?.ops?.["integrations.get"] as (i: unknown) => object;

export const ANNOTATION_SHOTS: Shot[] = [
  shot("insight", INSIGHT),
  shot("insight-truncated", INSIGHT, undefined, {
    ops: {
      ...ops,
      "annotations.list": (i: Record<string, unknown>) => ({
        annotations: i.after ? [] : ROWS,
        next: "older",
      }),
    },
  }),
  shot("insight-card", INSIGHT, pin(/A\/B test/)),
  shot("insight-cluster", INSIGHT, pin(/annotations$/)),
  shot("insight-form", INSIGHT, async (page) => {
    const box = await lane(page).boundingBox();
    if (!box) throw new Error("no lane");
    await page.mouse.move(box.x + box.width * 0.5, box.y + 10);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width * 0.62, box.y + 10, { steps: 4 });
    await page.mouse.up();
    await page.getByRole("textbox", { name: "Text" }).fill("Black Friday campaign");
  }),
  shot("insight-toggle", INSIGHT, async (page) => {
    await page.getByRole("button", { name: "Annotations", exact: true }).click();
  }),
  shot("insight-menu", INSIGHT, async (page) => {
    await page
      .locator(".u-over")
      .first()
      .click({ button: "right", position: { x: 200, y: 60 } });
  }),
  shot("dashboard", DASHBOARD),
  shot("dashboard-off", `${DASHBOARD}?annotations=off`),
  shot("list", `${BASE}/annotations?hidden=true`),
  shot("list-selected", `${BASE}/annotations`, async (page) => {
    await page.getByRole("checkbox", { name: "Select all annotations" }).click();
  }),
  shot("list-menu", `${BASE}/annotations`, async (page) => {
    await page.getByText("Pricing page").first().click({ button: "right" });
  }),
  shot("list-empty", `${BASE}/annotations`, undefined, {
    ops: { ...ops, "annotations.list": { annotations: [], next: null } },
  }),
  shot("new", `${BASE}/annotations`, undefined, { click: "Add annotation" }),
  shot("settings", `${BASE}/settings/annotations`),
  ...(grafana
    ? [
        shot("grafana", grafana.route, undefined, {
          ops: {
            ...grafana.ops,
            "integrations.get": (i: Record<string, unknown>) => ({
              ...getInstall(i),
              provides: ["alert_source", "annotation_sink", "annotation_source", "dashboard_sink"],
              config: {
                url: "https://grafana.acme.dev",
                annotations: "both",
                annotation_kinds: ["deploy", "incident", "manual"],
                annotation_tags: ["maintenance"],
                poll_interval_s: 30,
              },
            }),
            "integration_runs.list": {
              runs: [
                {
                  id: "irn_2",
                  kind: "sync",
                  status: "done",
                  stats: { read: 14, created: 2, updated: 1, deleted: 0, hidden: 0, skipped: 0 },
                  started_at: new Date(Date.now() - 21_000).toISOString(),
                  finished_at: new Date(Date.now() - 20_000).toISOString(),
                },
              ],
              next: null,
            },
          },
        }),
      ]
    : []),
];
