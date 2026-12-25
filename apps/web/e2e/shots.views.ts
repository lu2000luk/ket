// Screenshot fixtures of the views of #285 (15 §5.2, area `viewpages`): the `web`, `ai`, `ai_spend` and `revenue`
// pages from one `dashboards.run`, and each area band above its list page (the list's own fixtures, merged in).
import { viewOps } from "../src/test/view-fixtures";
import type { Fixture, Shot } from "./shots.manifest";

const BASE = "/acme/app/production";
const ops: Record<string, Fixture> = {
  ...viewOps(),
  "insights.web_live": {
    visitors: 37,
    pageviews: 112,
    minutes: 5,
    pages: [{ value: "/pricing", visitors: 9 }],
  },
};

/** The view pages, then a band shot per list page, each with the ops of `lists`' shot of that route. */
export function viewShots(lists: Shot[]): Shot[] {
  const listOps = (route: string) => lists.find((s) => s.route === route)?.ops ?? {};
  const pages: Shot[] = [
    { area: "viewpages", name: "web", route: `${BASE}/web`, ops, waitFor: "Top pages" },
    {
      area: "viewpages",
      name: "imported",
      route: `${BASE}/web`,
      ops: {
        ...ops,
        ...viewOps({
          web: {
            source: "project",
            tiles: (
              [
                ["cap", "cap.overview", 12, 2],
                ["countries", "cap.countries", 6, 4],
                ["uptime", "uptime.monitors", 6, 4],
              ] as const
            ).map(([id, widget, w, h]) => ({ id, type: "widget", widget, w, h })),
          },
        }),
      },
      waitFor: "Checkout API",
    },
    { area: "viewpages", name: "ai", route: `${BASE}/ai`, ops, waitFor: "Provider health" },
    {
      area: "viewpages",
      name: "ai-spend",
      route: `${BASE}/ai/spend`,
      ops,
      waitFor: "Spend by app",
    },
    { area: "viewpages", name: "revenue", route: `${BASE}/revenue`, ops, waitFor: "MRR movements" },
    {
      area: "export",
      name: "view-menu",
      route: `${BASE}/web`,
      ops,
      waitFor: "Top pages",
      clicks: ["More actions"],
      widths: [1280],
    },
    {
      area: "viewpages",
      name: "web-edit",
      route: `${BASE}/web`,
      ops,
      clicks: ["Customize", "Add tile"],
      widths: [1280],
      play: async (page) => {
        await page.getByRole("menuitem", { name: "Widget" }).hover();
        await page.getByRole("menuitem", { name: "Top pages" }).waitFor();
      },
    },
  ];
  const bands: Shot[] = ["issues", "releases", "feedback", "experiments", "flags"].map((p) => ({
    area: "viewpages",
    name: `band-${p}`,
    route: `${BASE}/${p}`,
    ops: { ...listOps(`${BASE}/${p}`), ...ops },
  }));
  return [
    ...pages,
    ...bands,
    {
      area: "viewpages",
      name: "band-flags-edit",
      route: `${BASE}/flags`,
      ops: { ...listOps(`${BASE}/flags`), ...ops },
      clicks: ["Customize Flag activity"],
      widths: [1280, 768],
    },
  ];
}
