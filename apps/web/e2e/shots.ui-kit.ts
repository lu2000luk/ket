// Screenshot fixtures of the UI Kit area (`/ui-kit`, roadmap #380): the gallery, starters, bindings and the item
// editor's views and dialogs. `ui_kit.compile` answers with a small inline module that mounts like a compiled item
// (`__ket_mount` over the look tokens, strings and props), so the live previews render without the server.
import type { Shot } from "./shots.manifest";

const MODULE = `export default null;
export function __ket_mount(_ui, o) {
  const host = document.createElement("div");
  o.target.append(host);
  const root = host.attachShadow({ mode: "open" });
  const tk = o.look[o.env.scheme] || o.look.light;
  const s = o.strings || {};
  const draw = (p) => {
    const q = p.survey && p.survey.questions ? p.survey.questions[p.step || 0] : null;
    const title = (p.message && p.message.title) || (q && q.text) || s.title || "We value your privacy";
    const body = (p.message && p.message.body) || p.summary || s.body || "We use cookies to measure traffic and improve the product.";
    const buttons = q
      ? Array.from({ length: 11 }, (_, i) => '<button class="chip">' + i + "</button>").join("")
      : '<button class="ghost">' + (s.secondary || s.deny || "Reject all") + '</button><button class="primary">' + (s.primary || s.accept || "Accept all") + "</button>";
    root.innerHTML =
      "<style>:host{all:initial}.p{position:fixed;inset:auto 16px 16px 16px;max-width:420px;margin-inline-start:auto;box-sizing:border-box;padding:16px;border-radius:" +
      o.look.radius + "px;background:" + tk.surface + ";color:" + tk.fg + ";border:1px solid " + tk.border +
      ";font:14px/1.45 " + o.look.font + ";box-shadow:0 12px 32px rgb(0 0 0/.16)}h2{margin:0 0 4px;font-size:15px}p{margin:0 0 12px;color:" + tk.muted +
      "}.row{display:flex;flex-wrap:wrap;gap:8px;justify-content:flex-end}button{font:inherit;border-radius:" + o.look.radius +
      "px;padding:6px 12px;border:1px solid " + tk.border + ";background:transparent;color:" + tk.fg + "}.primary{background:" + tk.accent +
      ";color:" + tk.accentFg + ";border-color:" + tk.accent + "}.chip{min-width:32px;padding:6px 0}</style>" +
      '<div class="p" role="dialog" aria-label="' + title + '" dir="' + o.env.dir + '"><h2>' + title + "</h2><p>" + body + '</p><div class="row">' + buttons + "</div></div>";
    root.querySelector(".primary")?.addEventListener("click", () => o.actions.grantAll && o.actions.grantAll());
  };
  draw(o.props || {});
  return { update: draw, unmount() { host.remove(); } };
}
`;

const build = (kb: number, budget: number | null) => ({
  entry: "4c1e9a0b.js",
  css: null,
  chunks: [],
  sizes: {
    js_gz: kb * 1024 - 380,
    css_gz: 380,
    total_gz: kb * 1024,
    runtime_gz: 4710,
    budget_kb: budget,
  },
  modules: [
    { path: "index.tsx", bytes: 2860 },
    { path: "@ket/ui-kit/runtime", bytes: 1980 },
    { path: "strings/en.json", bytes: 412 },
    { path: "components/Purpose.tsx", bytes: 966 },
  ],
  runtime: { family: "preact@11.2.0", files: [] },
  inline: { "4c1e9a0b.js": { encoding: "utf-8", content: MODULE } },
});

const T0 = "2026-12-04T09:12:00Z";
const items = [
  {
    id: "uik_banner",
    project_id: "prj_app",
    kind: "consent_banner",
    path: "ui/consent_banner/calm",
    title: "Calm consent banner",
    created_at: "2026-11-02T10:00:00Z",
    updated_at: T0,
    envs: [
      {
        env_id: "env_production",
        version_id: "uiv_3f2a",
        commit: "9c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f6a7b8c9d",
        status: "ready",
      },
    ],
    bindings: [{ env_id: "env_production", slot: "consent_banner" }],
  },
  {
    id: "uik_nps",
    project_id: "prj_app",
    kind: "survey",
    path: "ui/survey/calm-nps",
    title: "NPS, one question per screen",
    created_at: "2026-11-10T10:00:00Z",
    updated_at: "2026-12-01T16:40:00Z",
    envs: [
      {
        env_id: "env_production",
        version_id: "uiv_77b1",
        commit: "1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b",
        status: "ready",
      },
    ],
    bindings: [{ env_id: "env_production", slot: "survey:srv_01jq0nps" }],
  },
  {
    id: "uik_crash",
    project_id: "prj_app",
    kind: "crash_dialog",
    path: "ui/crash_dialog/apology",
    title: "Crash apology",
    created_at: "2026-11-21T10:00:00Z",
    updated_at: "2026-11-28T08:05:00Z",
    envs: [],
    bindings: [],
  },
  {
    id: "uik_promo",
    project_id: "prj_app",
    kind: "in_app",
    path: "ui/in_app/launch-card",
    title: "Launch card",
    created_at: "2026-11-25T10:00:00Z",
    updated_at: "2026-12-03T12:30:00Z",
    envs: [],
    bindings: [],
  },
];

const BANNER_TSX = `import type { ConsentUiProps } from "@ket/ui-kit";

export default function Banner({ strings: t, actions }: ConsentUiProps) {
  return (
    <div class="fixed inset-x-4 bottom-4 ms-auto max-w-sm rounded-ket border border-ket-line bg-ket-surface p-4 text-ket-fg shadow-lg">
      <h2 class="text-sm font-semibold">{t.title}</h2>
      <p class="mt-1 text-sm text-ket-muted">{t.body}</p>
      <div class="mt-3 flex justify-end gap-2">
        <button class="rounded-ket px-3 py-1.5 text-sm" onClick={actions.denyAll}>{t.deny}</button>
        <button class="rounded-ket bg-ket-accent px-3 py-1.5 text-sm text-ket-accent-fg" onClick={actions.grantAll}>
          {t.accept}
        </button>
      </div>
    </div>
  );
}
`;
const files = [
  {
    path: "ui.json",
    content: `${JSON.stringify(
      {
        kind: "consent_banner",
        title: "Calm consent banner",
        entry: "index.tsx",
        motion: {
          enter: { preset: "slide", easing: "cubic-bezier(0.2,0.8,0.2,1)", duration: 240 },
          exit: "fade-fast",
        },
        locales: { default: "en" },
        variants: { compact: { props: {} } },
      },
      null,
      2,
    )}\n`,
  },
  { path: "index.tsx", content: BANNER_TSX },
  {
    path: "strings/en.json",
    content: `${JSON.stringify(
      {
        accept: "Accept all",
        body: "We use cookies to measure traffic and improve the product. Choose what you allow.",
        deny: "Reject all",
        greeting: "Hi {name}, you have {count, plural, one {# choice} other {# choices}}",
        title: "We value your privacy",
      },
      null,
      2,
    )}\n`,
  },
  {
    path: "strings/de.json",
    content: `${JSON.stringify(
      {
        accept: "Alle akzeptieren",
        deny: "Alle ablehnen",
        title: "Deine Privatsphäre ist uns wichtig",
      },
      null,
      2,
    )}\n`,
  },
  {
    path: "strings/ar.json",
    content: `${JSON.stringify({ accept: "قبول الكل", title: "نحن نحترم خصوصيتك", greeting: "مرحبا {name}" }, null, 2)}\n`,
  },
  {
    path: "fixtures/default.json",
    content: `${JSON.stringify({ purposes: [{ key: "analytics", label: "Analytics" }] }, null, 2)}\n`,
  },
  { path: "fixtures/returning.json", content: "{}\n" },
  { path: "variants/compact/index.tsx", content: BANNER_TSX.replace("max-w-sm", "max-w-xs") },
  { path: "assets/logo.png", encoding: "base64", content: "iVBORw0KGgo=", bytes: 8, sha: "a1" },
].map((f) => ({ encoding: "utf-8", bytes: f.content.length, sha: f.path, ...f }));

const commits = [
  ["9c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f6a7b8c9d", "Softer accent and a slide-in", "Ada Lovelace", T0],
  [
    "5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d3e4f",
    "German and Arabic strings",
    "Grace Hopper",
    "2026-12-02T14:20:00Z",
  ],
  [
    "0b1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9c",
    "Create ui/consent_banner/calm",
    "Ada Lovelace",
    "2026-11-02T10:00:00Z",
  ],
].map(([sha, message, name, time], i, all) => ({
  sha,
  message,
  parents: all[i + 1] ? [all[i + 1][0]] : [],
  author: { name, email: `${name.split(" ")[0].toLowerCase()}@example.com`, time },
}));

const STARTER_DESIGNS = ["default", "minimal", "soft", "glass", "bold", "compact", "playful"];
const starters = STARTER_DESIGNS.map((d) => ({
  id: `consent_banner/${d}`,
  kind: "consent_banner",
  design: d,
  title: `${d[0].toUpperCase()}${d.slice(1)} consent banner`,
  files: {
    "ui.json": '{"kind":"consent_banner"}\n',
    "index.tsx": BANNER_TSX,
    "strings/en.json": "{}\n",
  },
}));

const look = { accent: "#0f766e", background: "#fbfaf7", contrast: 35, radius: 12 };

export const UI_KIT_OPS: Record<string, unknown> = {
  "ui_kit.list": { items, next: null },
  "ui_kit.get": (i: Record<string, unknown>) =>
    items.find((x) => x.id === i.item || x.path === i.item) ?? items[0],
  "ui_kit.files": { path: "ui/consent_banner/calm", commit: commits[0].sha, files },
  "ui_kit.compile": (i: Record<string, unknown>) => ({
    path: String(i.item),
    kind: "consent_banner",
    commit: commits[0].sha,
    status: "ready",
    diagnostics: [
      {
        file: "index.tsx",
        line: 9,
        col: 9,
        severity: "warning",
        code: "a11y-name",
        message: "This button's text comes from a string that is empty in ar",
      },
    ],
    build: build(5.2, 6),
  }),
  "ui_kit.starters": { starters },
  "ui_kit.bindings": {
    bindings: [
      {
        env_id: "env_production",
        slot: "consent_banner",
        item_id: "uik_banner",
        item_path: "ui/consent_banner/calm",
        version_id: "uiv_3f2a",
        variants: { experiment: "exp_01jq0banner", map: { control: null, compact: "compact" } },
        updated_at: T0,
        updated_by: "mem_1",
      },
      {
        env_id: "env_production",
        slot: "survey:srv_01jq0nps",
        item_id: "uik_nps",
        item_path: "ui/survey/calm-nps",
        version_id: "uiv_77b1",
        variants: null,
        updated_at: "2026-12-01T16:41:00Z",
        updated_by: "mem_1",
      },
      {
        env_id: "env_production",
        slot: "crash_dialog",
        item_id: "uik_crash",
        item_path: "ui/crash_dialog/apology",
        version_id: null,
        variants: null,
        updated_at: "2026-11-28T08:06:00Z",
        updated_by: "mem_1",
      },
    ],
    next: null,
  },
  "surveys.get": (i: Record<string, unknown>) => ({ id: i.id, name: "Post-checkout NPS" }),
  "ui_kit.history": { commits, next: null },
  "ui_kit.diff": {
    base: commits[1].sha,
    commit: commits[0],
    additions: 3,
    deletions: 2,
    files: [
      {
        path: "index.tsx",
        status: "modified",
        additions: 2,
        deletions: 1,
        hunks: [
          {
            old_start: 4,
            old_lines: 4,
            new_start: 4,
            new_lines: 5,
            lines: [
              "   return (",
              '-    <div class="fixed inset-x-4 bottom-4 rounded-ket bg-ket-surface p-4">',
              '+    <div class="fixed inset-x-4 bottom-4 ms-auto max-w-sm rounded-ket border border-ket-line bg-ket-surface p-4 text-ket-fg shadow-lg">',
              '+      <h2 class="text-sm font-semibold">{t.title}</h2>',
              '       <p class="mt-1 text-sm text-ket-muted">{t.body}</p>',
            ],
          },
        ],
      },
      {
        path: "ui.json",
        status: "modified",
        additions: 1,
        deletions: 1,
        hunks: [
          {
            old_start: 5,
            old_lines: 1,
            new_start: 5,
            new_lines: 1,
            lines: [
              '-  "motion": { "enter": "fade" },',
              '+  "motion": { "enter": { "preset": "slide", "duration": 240 } },',
            ],
          },
        ],
      },
    ],
    truncated: false,
  },
  "ui_kit.preview_links": { links: [], next: null },
  "feedback_settings.get": {
    project_id: "prj_app",
    env_id: "env_production",
    scope: "env",
    stored: { look },
    effective: { look },
    source: "env",
  },
  "git_repos.get": {
    id: "rep_app",
    project_id: "prj_app",
    default_branch: "main",
    clone_path: "/git/acme/app.git",
    branches: 3,
    envs: [
      { env_id: "env_production", slug: "production", branch: "env/production", protected: true },
    ],
  },
  "git_refs.list": {
    refs: [
      { name: "refs/heads/main", sha: commits[0].sha },
      { name: "refs/heads/banner-refresh", sha: commits[1].sha },
      { name: "refs/heads/env/production", sha: commits[0].sha },
    ],
    next: null,
  },
};

const ops = UI_KIT_OPS;
const area = "ui-kit";
const base = "/acme/app/production/ui-kit";
const item = `${base}/uik_banner`;

export const UI_KIT_SHOTS: Shot[] = (
  [
    { area, name: "gallery", route: base, ops },
    { area, name: "gallery-new", route: base, ops, click: "New UI" },
    {
      area,
      name: "gallery-empty",
      route: base,
      ops: { ...ops, "ui_kit.list": { items: [], next: null } },
    },
    { area, name: "starters", route: `${base}/starters`, ops },
    { area, name: "bindings", route: `${base}/bindings`, ops },
    { area, name: "editor-code", route: item, ops },
    { area, name: "editor-bind", route: item, ops, click: "Bind" },
    { area, name: "editor-locales", route: `${item}?tab=locales`, ops },
    { area, name: "editor-variants", route: `${item}?tab=variants`, ops },
    { area, name: "editor-history", route: `${item}?tab=history`, ops },
  ] as Shot[]
).map((s) => ({ ...s, frames: true }));
