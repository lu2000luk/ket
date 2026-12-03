// Screenshot fixtures of public links and embeds (08 §2.14): the public page of the growth dashboard (as a link and
// as an embed), a shared insight, a dead link, the Share dialog and `/:org/settings/shares`. The shared view runs
// each tile through the insights fixtures, as `shares.view` does on the server.
import { mockError } from "@ket/api/mock";
import { dashboardRows, insightRows, insightsOps } from "./shots.insights";
import type { Fixture, Shot } from "./shots.manifest";

const TOKEN = "ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa";
const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const ahead = (days: number) => new Date(Date.now() + days * 86_400_000).toISOString();
const RANGES = ["1h", "24h", "7d", "30d", "90d"];

const runQuery = insightsOps["insights.query"] as (input: Record<string, unknown>) => unknown;
const byId = new Map(insightRows.map((i) => [i.id, i]));

function sharedTile(t: (typeof dashboardRows)[number]["tiles"][number]) {
  const i = t.insight_id ? byId.get(t.insight_id) : undefined;
  const { viz, ...rest } = (i?.query ?? {}) as { viz?: unknown; kind?: string };
  return {
    id: t.id,
    type: t.type,
    title: t.title ?? null,
    w: t.w,
    h: t.h,
    viz: null,
    ...(t.type === "text" ? { text: t.text } : {}),
    insight: i
      ? { name: i.name, description: i.description, kind: rest.kind, viz: viz ?? null }
      : null,
    available: t.type === "text" || (!!i && rest.kind !== "sql"),
  };
}

function view(
  target: "dashboard" | "insight",
  mode: "link" | "embed",
  exportFormats: string[] = [],
): Fixture {
  const d = dashboardRows[0];
  const ins = byId.get("ins_funnel");
  const tiles =
    target === "dashboard"
      ? d.tiles.map(sharedTile)
      : [
          {
            ...sharedTile({
              id: "insight",
              type: "insight",
              insight_id: "ins_funnel",
              w: 12,
              h: 4,
            }),
          },
        ];
  return (input: Record<string, unknown>) => {
    const range = (input.range as string) ?? "30d";
    const out = {
      share: {
        mode,
        expires_at: ahead(26),
        max_range_days: 90,
        timezone: "Europe/Rome",
        export_formats: exportFormats,
      },
      target: {
        type: target,
        id: target === "dashboard" ? d.id : "ins_funnel",
        name: target === "dashboard" ? d.name : (ins?.name ?? ""),
        description: target === "dashboard" ? d.description : (ins?.description ?? null),
        interval: null,
        tiles,
      },
      range,
      ranges: RANGES,
      result: null as unknown,
    };
    if (!input.tile_id) return out;
    const tile =
      target === "dashboard"
        ? d.tiles.find((t) => t.id === input.tile_id)
        : { type: "insight", insight_id: "ins_funnel" };
    const q = byId.get(tile?.insight_id ?? "")?.query ?? {};
    out.result = runQuery({
      ...q,
      date_range: { from: `-${range}` },
      ...(tile?.type === "stat" && q.kind === "trends" ? { compare: "previous_period" } : {}),
    });
    return out;
  };
}

const share = (i: number, over: Record<string, unknown>) => ({
  id: `shl_${i}`,
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: "env_production",
  target_type: "dashboard",
  target_id: "dsh_growth",
  target_name: "Growth review",
  mode: "link",
  label: null,
  token_hint: ["x9Qa", "M2kd", "p0Lr", "Qz81", "aa7T", "h3Rw"][i % 6],
  signed: false,
  allowed_origins: [],
  locked_filters: [],
  max_range_days: 90,
  status: "active",
  expires_at: ahead(26),
  revoked_at: null,
  last_viewed_at: null,
  created_by: "mem_1",
  created_at: ago(9_000),
  ...over,
});

const SHARES = [
  share(0, { label: "Board meeting, Q4", last_viewed_at: ago(14) }),
  share(1, {
    mode: "embed",
    signed: true,
    label: "Customer admin panel",
    allowed_origins: ["https://admin.example.com"],
    last_viewed_at: ago(2),
    expires_at: ahead(340),
  }),
  share(2, {
    target_type: "insight",
    target_id: "ins_funnel",
    target_name: "Pricing → purchase funnel",
    last_viewed_at: ago(4_400),
    created_by: "mem_2",
  }),
  share(3, {
    project_id: "prj_web",
    env_id: "env_staging",
    target_id: "dsh_web",
    target_name:
      "Marketing site — weekly traffic, campaigns and the very long list of landing pages",
    label: "Agency report",
    status: "expired",
    expires_at: ago(3 * 1440),
    last_viewed_at: ago(5 * 1440),
  }),
  share(4, { target_name: null, label: null, mode: "embed" }),
];

const members = {
  members: [
    { id: "mem_1", name: "Ada Lovelace", email: "ada@example.com" },
    { id: "mem_2", name: null, email: "grace.hopper@example.com" },
  ],
  next: null,
};

const settingsOps: Record<string, Fixture> = {
  "shares.list": { shares: SHARES, next: null },
  "members.list": members,
};

const dialogOps: Record<string, Fixture> = {
  ...insightsOps,
  "shares.list": (input: Record<string, unknown>) => ({
    shares: SHARES.filter((s) => s.target_id === input.target_id && s.status === "active"),
    next: null,
  }),
};

export const shareShots: Shot[] = [
  {
    area: "shares",
    name: "public-dashboard",
    route: `/s/${TOKEN}`,
    ops: { "shares.view": view("dashboard", "link") },
  },
  {
    area: "shares",
    name: "public-dashboard-export",
    route: `/s/${TOKEN}`,
    ops: { "shares.view": view("dashboard", "link", ["csv", "xlsx", "png"]) },
  },
  {
    area: "shares",
    name: "public-insight-export",
    route: `/s/${TOKEN}`,
    ops: { "shares.view": view("insight", "link", ["csv", "png"]) },
    clicks: ["Export"],
  },
  {
    area: "shares",
    name: "embed-dashboard",
    route: `/s/${TOKEN}?range=7d`,
    ops: { "shares.view": view("dashboard", "embed") },
  },
  {
    area: "shares",
    name: "public-insight",
    route: `/s/${TOKEN}`,
    ops: { "shares.view": view("insight", "link") },
  },
  {
    area: "shares",
    name: "public-gone",
    route: `/s/${TOKEN}`,
    waitFor: "This link is not available",
    ops: {
      "shares.view": () => {
        throw mockError("not_found", "share not found");
      },
    },
  },
  {
    area: "shares",
    name: "share-dialog",
    route: "/acme/app/production/dashboards/dsh_growth",
    ops: dialogOps,
    click: "Share",
  },
  {
    area: "shares",
    name: "share-dialog-downloads",
    route: "/acme/app/production/dashboards/dsh_growth",
    ops: dialogOps,
    click: "Share",
    steps: [{ click: "Allow downloads", role: "switch" }],
  },
  {
    area: "shares",
    name: "share-dialog-embed",
    route: "/acme/app/production/dashboards/dsh_growth",
    ops: dialogOps,
    click: "Share",
    steps: [
      { click: "Embed" },
      { fill: "Allowed origins", value: "https://admin.example.com, https://*.example.com" },
      { click: "Require signed URLs", role: "switch" },
      { click: "Create embed" },
    ],
  },
  {
    area: "shares",
    name: "share-created",
    route: "/acme/app/production/dashboards/dsh_growth",
    ops: {
      ...dialogOps,
      "shares.create": {
        share: SHARES[1],
        token: TOKEN,
        url: `https://ket.example.com/s/${TOKEN}`,
        embed_secret: "Zx8mQ4pLr0aT7vW2nK9cYb5sHd3eFg6jUo1iRq8wXyA",
      },
    },
    click: "Share",
    steps: [
      { click: "Embed" },
      { fill: "Allowed origins", value: "https://admin.example.com" },
      { click: "Require signed URLs", role: "switch" },
      { click: "Create embed" },
    ],
  },
  {
    area: "shares",
    name: "public-tile-429",
    route: `/s/${TOKEN}`,
    ops: {
      "shares.view": (input: Record<string, unknown>) => {
        if (input.tile_id === dashboardRows[0].tiles[1]?.id)
          throw mockError("rate_limited", "too many requests", { retryAfter: 1 });
        return (view("dashboard", "link") as (i: Record<string, unknown>) => unknown)(input);
      },
    },
  },
  { area: "shares", name: "settings", route: "/acme/settings/shares", ops: settingsOps },
  {
    area: "shares",
    name: "settings-revoked",
    route: "/acme/settings/shares?status=revoked",
    ops: {
      ...settingsOps,
      "shares.list": {
        shares: SHARES.map((s, i) =>
          i % 2 ? { ...s, status: "revoked", revoked_at: ago(60 * i) } : s,
        ),
        next: null,
      },
    },
  },
  {
    area: "shares",
    name: "settings-empty",
    route: "/acme/settings/shares",
    ops: { "shares.list": { shares: [], next: null }, "members.list": members },
  },
];
