// Screenshot fixtures of entity icons (owner item 3n, area `icons`): dashboards with emoji and Lucide icons in the
// list, a dashboard page with its icon (pinned in the sidebar), the picker open on each tab, and event definitions.
import { expect, type Page } from "@playwright/test";
import { dashboardRows, insightsOps } from "./shots.insights";
import type { Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const ICONS = [
  { type: "emoji", value: "📈" },
  { type: "icon", value: "rocket", color: "chart-3" },
  null,
];
const dashboards = dashboardRows.map((d, i) => ({ ...d, icon: ICONS[i] ?? null }));
const ops = {
  ...insightsOps,
  "dashboards.list": { dashboards, next: null },
  "dashboards.get": (input: Record<string, unknown>) => dashboards.find((d) => d.id === input.id),
  "events.list_definitions": {
    definitions: [
      ["$pageview", { type: "emoji", value: "👀" }],
      ["signup", { type: "emoji", value: "🎉" }],
      ["checkout", { type: "icon", value: "shopping-cart", color: "chart-2" }],
      ["plan_upgraded", { type: "emoji", value: "🚀" }],
      ["feature_used", null],
    ].map(([name, icon], i) => ({
      name,
      icon,
      description: i === 2 ? "Order placed" : null,
      tags: [],
      verified: i < 3,
      hidden: false,
      builtin: name === "$pageview",
      first_seen: "2026-10-01T10:00:00Z",
      last_seen: new Date(Date.now() - (i + 1) * 3_600_000).toISOString(),
      volume_30d: 48_210 - i * 9_000,
    })),
    total: 5,
  },
};
// the dashboard page pinned, so the sidebar shows the pin with its icon
const pinned = {
  "ket:nav:pins:mem_1:prj_app": JSON.stringify([
    {
      path: "/dashboards/dsh_growth",
      label: "Growth review",
      icon: { type: "emoji", value: "📈" },
    },
    {
      path: "/dashboards/dsh_onboarding",
      label: "Onboarding",
      icon: { type: "icon", value: "rocket", color: "chart-3" },
    },
  ]),
  "ket:icons:recent:mem_1": JSON.stringify([
    { type: "emoji", value: "📈" },
    { type: "emoji", value: "🚀" },
    { type: "emoji", value: "🧪" },
    { type: "icon", value: "chart-line" },
  ]),
};

// Opens the picker (Emoji first), then `tab`; each must draw its grid: emoji from their chunk (data URLs, not a
// request per emoji), Lucide icons from the set's chunk
const openPicker = (tab?: string, filter?: string) => async (page: Page) => {
  await page.getByRole("button", { name: "Change icon" }).click();
  await page.getByRole("tab", { name: "Emoji" }).waitFor();
  const cells = page.getByRole("listbox").getByRole("option");
  await expect(cells.locator('img[src^="data:image/svg+xml"]').nth(60)).toBeVisible();
  if (tab) await page.getByRole("tab", { name: tab }).click();
  const box = page.getByRole("combobox", { name: tab ?? "Emoji" });
  await box.waitFor();
  if (tab === "Icons") await expect(cells.locator("svg").nth(60)).toBeVisible();
  if (filter) await box.fill(filter);
  await expect(cells.first()).toBeVisible();
};

// Lucide icons draw from a lazy chunk: give it a moment before the shot
const settle = async (page: Page) => {
  await page.waitForTimeout(800);
};

export const ICON_SHOTS: Shot[] = [
  {
    area: "icons",
    name: "dashboards",
    route: `${BASE}/dashboards`,
    ops,
    storage: pinned,
    play: settle,
  },
  {
    area: "icons",
    name: "dashboard",
    route: `${BASE}/dashboards/dsh_growth`,
    ops,
    storage: pinned,
    play: settle,
  },
  {
    area: "icons",
    name: "palette",
    route: `${BASE}/dashboards`,
    ops: {
      ...ops,
      "flags.list": { flags: [], next: null },
      "scripts.list": { scripts: [], next: null },
      "cohorts.list": { cohorts: [], next: null },
      "experiments.list": {
        experiments: [
          {
            id: "exp_1",
            key: "checkout-v2",
            name: "Checkout v2",
            icon: { type: "emoji", value: "🧪" },
          },
        ],
        next: null,
      },
    },
    storage: pinned,
    play: async (page) => {
      await page.keyboard.press("Control+k");
      await page.getByRole("dialog").waitFor();
      await page.keyboard.type("dashboard");
      await settle(page);
    },
  },
  {
    area: "icons",
    name: "picker-emoji",
    route: `${BASE}/dashboards/dsh_growth`,
    ops,
    storage: pinned,
    play: openPicker(),
  },
  {
    area: "icons",
    name: "picker-icons",
    route: `${BASE}/dashboards/dsh_onboarding`,
    ops,
    storage: pinned,
    play: openPicker("Icons", "chart"),
  },
  {
    area: "icons",
    name: "picker-upload",
    route: `${BASE}/dashboards/dsh_growth`,
    ops,
    storage: pinned,
    // every tab in turn, back to Emoji (its chunk stays loaded), then Upload for the shot
    play: async (page) => {
      await openPicker("Icons")(page);
      const tab = (name: string) => page.getByRole("tab", { name }).click();
      await tab("Upload");
      await expect(page.getByRole("button", { name: "Choose an image" })).toBeVisible();
      await tab("Emoji");
      await expect(
        page.locator('[role=option] img[src^="data:image/svg+xml"]').first(),
      ).toBeVisible();
      await tab("Upload");
    },
  },
  {
    area: "icons",
    name: "events",
    route: `${BASE}/events/definitions`,
    ops,
    storage: pinned,
    waitFor: "checkout",
    play: settle,
  },
];
