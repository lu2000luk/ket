// Context menus and the "…" menus of every shared surface (DESIGN.md "Context menus"), opened over the fixtures of
// the pages that own them.
import type { Locator, Page } from "@playwright/test";
import type { Shot } from "./shots.manifest";

const opened = (page: Page) => page.getByRole("menu").first().waitFor();
const rightClick = async (page: Page, at: Locator, position?: { x: number; y: number }) => {
  await at.click({ button: "right", position });
  await opened(page);
};

export function menuShots(all: Shot[]): Shot[] {
  const on = (base: string, name: string, play: Shot["play"], extra: Partial<Shot> = {}): Shot => {
    const from = all.find((s) => `${s.area}/${s.name}` === base);
    if (!from) throw new Error(`shots.menus.ts: no shot ${base}`);
    const { clicks: _, ...rest } = from;
    return { ...rest, area: "menus", name, play, widths: [1280, 768], ...extra };
  };
  const row = (page: Page, text: string | RegExp) =>
    page.locator("tr[data-row]").filter({ hasText: text }).first();
  return [
    on("insights/dashboards", "row", (page) =>
      rightClick(page, page.locator("tr[data-row]").nth(1), { x: 220, y: 18 }),
    ),
    on("insights/dashboards", "row-more", async (page) => {
      await page.locator("tr[data-row]").nth(1).getByRole("button").last().click();
      await opened(page);
    }),
    on("insights/dashboard", "tile-submenu", async (page) => {
      await rightClick(page, page.locator("[data-tile] header").first(), { x: 40, y: 20 });
      await page.getByRole("menuitem", { name: "Size" }).hover();
      await page.getByRole("menu").nth(1).waitFor();
    }),
    on("insights/dashboard", "chart-point", async (page) => {
      const over = page.locator(".u-over").first();
      const box = await over.boundingBox();
      await rightClick(page, over, { x: (box?.width ?? 200) / 2, y: (box?.height ?? 80) / 2 });
    }),
    on("insights/dashboard", "header", (page) => rightClick(page, page.locator("h1").first())),
    on("views/overview-default", "kpi", (page) =>
      rightClick(page, page.locator("[data-numeric]").first()),
    ),
    on(
      "shell/overview",
      "nav",
      (page) => rightClick(page, page.locator("[data-slot=sidebar] a[data-nav-row]").nth(3)),
      { widths: [1280] },
    ),
    on("git/branches", "branch", async (page) => {
      await page
        .getByRole("button", { name: /^Actions for/ })
        .last()
        .click();
      await opened(page);
    }),
    on("ai-config/catalog", "model", (page) => rightClick(page, row(page, /gpt-5-mini/))),
    on("settings/audit", "confirm", async (page) => {
      await page
        .getByRole("button", { name: /^More actions for/ })
        .first()
        .click();
      await page.getByRole("menuitem", { name: "Delete" }).click();
      await page.getByRole("alertdialog").waitFor();
    }),
  ];
}
