// UI Kit helpers (19 §13, roadmap #380): item kinds and slots, the preview's look and props, linking an inline
// compile into importable modules, the locale matrix and the placeholder check of translations, worst-case data.

import type { Schemas } from "@ket/api";
import { derive, type Look } from "@ket/ui/feedback";
import type { MessageKey } from "./i18n";

export type UiItem = Schemas["UiItem"];
export type UiVersion = Schemas["UiVersion"];
export type UiBinding = Schemas["UiBinding"];
export type UiPreviewLink = Schemas["UiPreviewLink"];
export type { Look };

export const KINDS = [
  "consent_banner",
  "survey",
  "survey_kit",
  "feedback_widget",
  "crash_dialog",
  "in_app",
  "component",
  "email",
] as const;
export type Kind = (typeof KINDS)[number];
/** the kinds the SDK shows (they have a preview, starters and a slot) */
export const SHOWN: Kind[] = [
  "consent_banner",
  "survey",
  "feedback_widget",
  "crash_dialog",
  "in_app",
];

export const KIND_LABEL: Record<Kind, MessageKey> = {
  consent_banner: "uikit.k_consent_banner",
  survey: "uikit.k_survey",
  survey_kit: "uikit.k_survey_kit",
  feedback_widget: "uikit.k_feedback_widget",
  crash_dialog: "uikit.k_crash_dialog",
  in_app: "uikit.k_in_app",
  component: "uikit.k_component",
  email: "uikit.k_email",
};

/** The slots an item of `kind` can serve (19 §11.1); `:` slots take a survey id or a message key. */
export const SLOTS: Partial<Record<Kind, string[]>> = {
  consent_banner: ["consent_banner"],
  feedback_widget: ["feedback_widget"],
  crash_dialog: ["crash_dialog"],
  survey: ["survey", "survey:"],
  survey_kit: ["survey_kit", "survey_kit:"],
  in_app: ["in_app", "in_app:"],
};
export const slotKind = (slot: string) => slot.split(":")[0] as Kind;

/** The actions a kind's UI may call (19 §3): the preview logs them. */
export const ACTIONS: Partial<Record<Kind, string[]>> = {
  consent_banner: ["grantAll", "denyAll", "save", "openPreferences"],
  survey: ["answer", "next", "back", "submit", "dismiss"],
  feedback_widget: ["submit", "captureScreenshot", "close"],
  crash_dialog: ["submit", "close"],
  in_app: ["click", "dismiss", "track"],
};
/** modal kinds get the runtime's focus trap */
export const MODAL: Kind[] = ["crash_dialog", "in_app"];

/** Realistic preview props per kind, under an item's fixture (a fixture may set only what it changes). */
export const SAMPLE_PROPS: Partial<Record<Kind, Record<string, unknown>>> = {
  consent_banner: {
    purposes: [
      { key: "analytics", label: "Analytics", required: false, granted: null },
      { key: "marketing", label: "Marketing", required: false, granted: null },
    ],
    links: { policy: "https://example.com/privacy" },
  },
  survey: {
    survey: {
      id: "srv_preview",
      questions: [
        {
          id: "q1",
          type: "rating",
          text: "How likely are you to recommend us to a friend?",
          settings: { scale: 10 },
        },
        { id: "q2", type: "open", text: "What is the main reason for your score?" },
      ],
    },
    step: 0,
    answers: {},
  },
  feedback_widget: { config: { kinds: ["idea", "bug", "other"], email: true, screenshots: true } },
  crash_dialog: {
    crashId: "crh_preview",
    summary: "TypeError: Cannot read properties of undefined (reading 'total')",
  },
  in_app: {
    message: {
      title: "New: shared dashboards",
      body: "Invite your team and build dashboards together.",
      buttons: [{ label: "Try it" }, { label: "Later" }],
    },
  },
};

const isObj = (v: unknown): v is Record<string, unknown> =>
  !!v && typeof v === "object" && !Array.isArray(v);

/** `b` over `a`, objects merged deeply, arrays and values replaced. */
export function deepMerge(a: unknown, b: unknown): unknown {
  if (!isObj(a) || !isObj(b)) return b === undefined ? a : b;
  const out: Record<string, unknown> = { ...a };
  for (const [k, v] of Object.entries(b)) out[k] = deepMerge(a[k], v);
  return out;
}

const LONG =
  "Wolfeschlegelsteinhausenbergerdorff-Überprüfungsverfahrensbeschleunigungsgesetz and a sentence that keeps going far past where a designer would stop";
const RTL_TEXT = "هذه رسالة طويلة لاختبار الاتجاه من اليمين إلى اليسار";

/**
 * Worst-case data (19 §13.3, `break-ui`): every string becomes long, RTL or empty in turn, lists grow to 12 items,
 * numbers get huge. Deterministic, so a screenshot is stable.
 */
export function worstCase(v: unknown, path = ""): unknown {
  if (typeof v === "string") {
    if (/(^|\.)(id|key|type|url|href|policy|image)$/i.test(path) || /^https?:/.test(v)) return v;
    const h = [...path].reduce((n, c) => n + c.charCodeAt(0), 0) % 3;
    return h === 0 ? `${v} ${LONG}` : h === 1 ? RTL_TEXT : "";
  }
  if (typeof v === "number") return v === 0 ? 0 : v * 1_000_003;
  if (Array.isArray(v)) {
    const items = v.length
      ? Array.from({ length: Math.max(12, v.length) }, (_, i) => v[i % v.length])
      : v;
    return items.map((x, i) => worstCase(x, `${path}[${i}]`));
  }
  if (isObj(v))
    return Object.fromEntries(
      Object.entries(v).map(([k, x]) => [k, worstCase(x, path ? `${path}.${k}` : k)]),
    );
  return v;
}

/** The kit runtime's look input from the env's three inputs (as `@ket/js` builds it, 19 §13.3). */
export function uiLook(l: Look | null | undefined) {
  const look = l ?? {};
  const tokens = (dark: boolean) => {
    const t = derive(look, dark);
    return {
      surface: t.bg,
      fg: t.fg,
      muted: t.muted,
      border: t.border,
      line: t.line,
      accent: t.accent,
      accentFg: t["accent-fg"],
      error: t.error,
      backdrop: dark ? "rgb(0 0 0/.6)" : "rgb(0 0 0/.4)",
    };
  };
  return {
    light: tokens(false),
    dark: tokens(true),
    scheme: look.scheme ?? "auto",
    radius: look.radius ?? 12,
    font: look.font ?? "system-ui,sans-serif",
  };
}

// --- linking an inline compile ------------------------------------------------------------------------------

export interface InlineFile {
  encoding?: string;
  content?: string;
}
export interface CompileBuild {
  entry?: string;
  css?: string | null;
  chunks?: string[];
  sizes?: {
    js_gz?: number;
    css_gz?: number;
    total_gz?: number;
    runtime_gz?: number;
    budget_kb?: number | null;
  };
  modules?: { path: string; bytes: number }[];
  runtime?: { family?: string; files?: string[] };
  inline?: Record<string, InlineFile>;
}

const MIME: Record<string, string> = {
  js: "text/javascript",
  css: "text/css",
  json: "application/json",
  svg: "image/svg+xml",
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
  avif: "image/avif",
  woff: "font/woff",
  woff2: "font/woff2",
};
const ext = (f: string) => f.split(".").pop()?.toLowerCase() ?? "";
const b64 = (s: string) => {
  const bytes = new TextEncoder().encode(s);
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin);
};

/**
 * Turns a compile's `inline` files into data URLs a sandboxed frame can import: each `./<file>` reference inside a
 * JS or CSS file is replaced by the data URL of that file, dependencies first (the names are content hashes, so
 * the graph is acyclic). Returns the entry's URL and the CSS text (with its asset URLs resolved).
 */
export function linkModules(build: CompileBuild): { url: string; css: string } | null {
  const files = build.inline;
  if (!files || !build.entry || !files[build.entry]) return null;
  const urls = new Map<string, string>();
  const text = (f: string) => {
    const x = files[f];
    return x?.encoding === "base64" ? atob(x.content ?? "") : (x?.content ?? "");
  };
  const rewrite = (src: string, seen: Set<string>) =>
    src.replace(/\.\/([0-9A-Za-z_.-]+\.[a-z0-9]+)/g, (m, name: string) =>
      name in files && !seen.has(name) ? urlOf(name, seen) : m,
    );
  const urlOf = (name: string, seen: Set<string>): string => {
    const hit = urls.get(name);
    if (hit) return hit;
    const x = files[name];
    const e = ext(name);
    const type = MIME[e] ?? "application/octet-stream";
    let url: string;
    if (e === "js" || e === "css") {
      const body = rewrite(text(name), new Set([...seen, name]));
      url = `data:${type};base64,${b64(body)}`;
    } else {
      url = `data:${type};base64,${x.encoding === "base64" ? x.content : b64(x.content ?? "")}`;
    }
    urls.set(name, url);
    return url;
  };
  const url = urlOf(build.entry, new Set());
  const css = build.css && files[build.css] ? rewrite(text(build.css), new Set([build.css])) : "";
  return { url, css };
}

// --- files ---------------------------------------------------------------------------------------------------

export type Files = Record<string, string>;

/** Monaco's language of a file. */
export function languageOf(path: string): string {
  const e = ext(path);
  if (e === "tsx" || e === "ts" || e === "jsx" || e === "js" || e === "mjs") return "typescript";
  if (e === "html") return "html";
  if (e === "css") return "css";
  if (e === "json") return "json";
  return "plaintext";
}

export interface TreeNode {
  name: string;
  path: string;
  children?: TreeNode[];
}

/** The nested file tree of flat paths: directories first, then files, both by name. */
export function fileTree(paths: string[]): TreeNode[] {
  const root: TreeNode = { name: "", path: "", children: [] };
  for (const p of paths) {
    let node = root;
    const parts = p.split("/");
    parts.forEach((part, i) => {
      const path = parts.slice(0, i + 1).join("/");
      const last = i === parts.length - 1;
      node.children ??= [];
      let next = node.children.find((c) => c.name === part && !!c.children === !last);
      if (!next) {
        next = last ? { name: part, path } : { name: part, path, children: [] };
        node.children.push(next);
      }
      node = next;
    });
  }
  const sort = (ns: TreeNode[]): TreeNode[] =>
    ns
      .sort((a, b) =>
        !!b.children === !!a.children ? a.name.localeCompare(b.name) : b.children ? 1 : -1,
      )
      .map((n) => (n.children ? { ...n, children: sort(n.children) } : n));
  return sort(root.children ?? []);
}

/** The working-set changes of `files` against `base`: changed and new files, then deletions. */
export function changes(base: Files, files: Files) {
  const out: { path: string; content?: string; delete?: boolean }[] = [];
  for (const [p, c] of Object.entries(files)) if (base[p] !== c) out.push({ path: p, content: c });
  for (const p of Object.keys(base)) if (!(p in files)) out.push({ path: p, delete: true });
  return out;
}

export const parseJson = (s: string | undefined): Record<string, unknown> | null => {
  if (!s) return null;
  try {
    const v = JSON.parse(s);
    return isObj(v) ? v : null;
  } catch {
    return null;
  }
};

/** The item's manifest (`ui.json`), `{}` when missing or broken. */
export const manifestOf = (files: Files) => parseJson(files["ui.json"]) ?? {};

/** `ui.json` text with `patch` merged in (keys set to undefined are removed), pretty-printed like the server. */
export function patchManifest(text: string | undefined, patch: Record<string, unknown>): string {
  const m = { ...(parseJson(text) ?? {}), ...patch };
  for (const [k, v] of Object.entries(m)) if (v === undefined) delete m[k];
  return `${JSON.stringify(m, null, 2)}\n`;
}

/** The fixtures of an item: `fixtures/<name>.json` → name → props. */
export function fixturesOf(files: Files): Record<string, Record<string, unknown>> {
  const out: Record<string, Record<string, unknown>> = {};
  for (const [p, c] of Object.entries(files)) {
    const m = /^fixtures\/(.+)\.json$/.exec(p);
    if (m) out[m[1]] = parseJson(c) ?? {};
  }
  return out;
}

/** Variant keys: `variants/<key>/…` directories and props-only `ui.json` variants. */
export function variantsOf(files: Files): string[] {
  const keys = new Set<string>();
  for (const p of Object.keys(files)) {
    const m = /^variants\/([^/]+)\//.exec(p);
    if (m) keys.add(m[1]);
  }
  const v = manifestOf(files).variants;
  if (isObj(v)) for (const k of Object.keys(v)) keys.add(k);
  return [...keys].sort();
}

/** The files of variant `key`: its overlay files replace the base ones (19 §11.2). */
export function variantFiles(files: Files, key: string): Files {
  const out: Files = {};
  const prefix = `variants/${key}/`;
  for (const [p, c] of Object.entries(files)) if (!p.startsWith("variants/")) out[p] = c;
  for (const [p, c] of Object.entries(files))
    if (p.startsWith(prefix)) out[p.slice(prefix.length)] = c;
  return out;
}

/** A variant's props-only overrides from `ui.json` `variants: {key: {props}}`. */
export function variantProps(files: Files, key: string | null): Record<string, unknown> {
  const v = manifestOf(files).variants;
  if (!key || !isObj(v) || !isObj(v[key])) return {};
  const p = (v[key] as Record<string, unknown>).props;
  return isObj(p) ? p : {};
}

// --- locales -----------------------------------------------------------------------------------------------

const RTL = new Set(["ar", "he", "fa", "ur", "ps", "dv", "yi", "ku", "sd", "ug"]);

/** Whether `locale` reads right to left: the manifest's `locales.rtl`, else the language. */
export function isRtl(locale: string, manifest: Record<string, unknown> = {}): boolean {
  const l = manifest.locales;
  if (isObj(l) && Array.isArray(l.rtl)) return l.rtl.includes(locale);
  return RTL.has(locale.split("-")[0]);
}

export interface LocaleTable {
  /** the default locale first */
  locales: string[];
  keys: string[];
  values: Record<string, Record<string, string>>;
  default: string;
}

/** The locale matrix of an item: `strings/<locale>.json` files, keys of every locale. */
export function localeTable(files: Files): LocaleTable {
  const values: Record<string, Record<string, string>> = {};
  for (const [p, c] of Object.entries(files)) {
    const m = /^strings\/([^/]+)\.json$/.exec(p);
    if (!m) continue;
    const obj = parseJson(c) ?? {};
    values[m[1]] = Object.fromEntries(
      Object.entries(obj).filter((e): e is [string, string] => typeof e[1] === "string"),
    );
  }
  const l = manifestOf(files).locales;
  const def =
    isObj(l) && typeof l.default === "string"
      ? l.default
      : "en" in values
        ? "en"
        : (Object.keys(values)[0] ?? "en");
  values[def] ??= {};
  const locales = [
    def,
    ...Object.keys(values)
      .filter((x) => x !== def)
      .sort(),
  ];
  const keys = [...new Set(locales.flatMap((x) => Object.keys(values[x])))].sort();
  return { locales, keys, values, default: def };
}

/** The keys of the default locale that `locale` lacks or leaves empty. */
export const missingKeys = (t: LocaleTable, locale: string) =>
  Object.keys(t.values[t.default] ?? {}).filter((k) => !(t.values[locale]?.[k] ?? ""));

/** `strings/<locale>.json` text of a locale's values (keys sorted, pretty like the server). */
export const stringsFile = (values: Record<string, string>) =>
  `${JSON.stringify(Object.fromEntries(Object.entries(values).sort(([a], [b]) => a.localeCompare(b))), null, 2)}\n`;

/** The chosen locale's strings over the default locale's (missing keys fall back, 19 §11.3). */
export function stringsFor(files: Files, locale: string): Record<string, string> {
  const t = localeTable(files);
  return {
    ...t.values[t.default],
    ...Object.fromEntries(Object.entries(t.values[locale] ?? {}).filter(([, v]) => v)),
  };
}

/**
 * The placeholders a translation must keep (mirrors the server's `Ket.Ops.UiKit.Placeholders`): ICU arguments
 * with their plural/select keys, `{{ name }}` and printf tokens, sorted; null when the braces do not balance.
 */
export function placeholders(s: string): string[] | null {
  let i = 0;
  const toks: string[] = [];
  const msg = (depth: number): boolean => {
    while (i < s.length) {
      const c = s[i];
      if (c === "}") return depth > 0;
      if (s.startsWith("'{", i)) {
        const end = s.indexOf("'", i + 2);
        i = end < 0 ? s.length : end + 1;
      } else if (s.startsWith("{{", i)) {
        const end = s.indexOf("}}", i + 2);
        if (end < 0) return false;
        toks.push(`{{${s.slice(i + 2, end).trim()}}}`);
        i = end + 2;
      } else if (c === "{") {
        i++;
        if (!arg(depth)) return false;
      } else i++;
    }
    return depth === 0;
  };
  const arg = (depth: number): boolean => {
    const m = /^\s*([\w.]+)\s*(?:,\s*(\w+)\s*)?/.exec(s.slice(i));
    if (!m) return false;
    i += m[0].length;
    const [, name, type] = m;
    if (!type) {
      if (s[i] !== "}") return false;
      i++;
      toks.push(`{${name}}`);
      return true;
    }
    toks.push(`{${name},${type}}`);
    if (!["plural", "select", "selectordinal"].includes(type)) {
      const end = s.indexOf("}", i);
      if (end < 0) return false;
      i = end + 1;
      return true;
    }
    if (s[i] === ",") i++;
    for (;;) {
      const rest = s.slice(i);
      const close = /^\s*\}/.exec(rest);
      if (close) {
        i += close[0].length;
        return true;
      }
      const opt = /^\s*(offset:\d+\s+)?(=?\w+)\s*\{/.exec(rest);
      if (!opt) return false;
      i += opt[0].length;
      toks.push(`${name}:${opt[2]}`);
      if (!msg(depth + 1) || s[i] !== "}") return false;
      i++;
    }
  };
  if (!msg(0)) return null;
  for (const m of s.matchAll(/%(?:\{\w+\}|[sd])/g)) toks.push(m[0]);
  return toks.sort();
}

/** Why `target` does not keep `source`'s placeholders, or null. */
export function placeholderIssue(source: string, target: string): string | null {
  const a = placeholders(source);
  if (!a || !target) return null;
  const b = placeholders(target);
  if (!b) return "unbalanced";
  return a.join(" ") === b.join(" ") ? null : "differ";
}

// --- sizes -------------------------------------------------------------------------------------------------

/** Default size budgets in KB per kind (19 §6.6), when `ui.json` sets none. */
export const BUDGET_KB: Partial<Record<Kind, number>> = {
  consent_banner: 6,
  survey: 12,
  survey_kit: 8,
  feedback_widget: 12,
  crash_dialog: 8,
  in_app: 10,
};

export const kb = (bytes: number | undefined | null) =>
  bytes == null ? "—" : bytes < 1024 ? `${bytes} B` : `${(bytes / 1024).toFixed(1)} KB`;
