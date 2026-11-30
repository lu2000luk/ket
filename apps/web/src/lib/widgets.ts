// The widget studio (`/settings/widgets`, 06 §3.6 "Widget look"): which widgets it styles, the feedback settings keys
// it edits, the built-in values a cleared key falls back to, a label → value derivation, and the "Get code" snippets.
// The look itself is `@ket/ui`'s `Look`, stored as `look` in the feedback settings and served to the SDK.
import type { Look } from "@ket/ui/feedback";
import type { FeedbackSettingsFields, SentimentOption } from "@/lib/feedback";
import { BUILTIN_KINDS, BUILTIN_OPTIONS } from "@/lib/feedback";

export type { Look };

export const WIDGETS = ["feedback", "crash", "banner"] as const;
export type Widget = (typeof WIDGETS)[number];

/** The feedback settings keys the studio edits (the rest stay on the Feedback settings page). */
export const WIDGET_KEYS = [
  "look",
  "kinds",
  "sentiment_options",
  "email_field",
  "screenshots",
  "consent_text",
] as const;
export type WidgetKey = (typeof WIDGET_KEYS)[number];

export interface WidgetFields {
  look: Look | null;
  kinds: string[];
  sentiment_options: SentimentOption[];
  email_field: boolean;
  screenshots: boolean;
  consent_text: string | null;
}

export const BUILTIN: WidgetFields = {
  look: null,
  kinds: BUILTIN_KINDS,
  sentiment_options: BUILTIN_OPTIONS,
  email_field: true,
  screenshots: true,
  consent_text: null,
};

/** The edits of one scope: a value sets the key there, null clears it (it is inherited again). */
export type Patch = Partial<{ [K in WidgetKey]: WidgetFields[K] | null }>;

/**
 * What the widget shows at a scope after the unsaved `patch`: a patched key wins, a cleared one is `inherited`'s
 * (the project default for an env, the built-in set for the project), the rest is the scope's effective value.
 */
export function resolve(
  effective: FeedbackSettingsFields,
  inherited: WidgetFields,
  patch: Patch,
): WidgetFields {
  const out = { ...inherited } as Record<WidgetKey, unknown>;
  for (const k of WIDGET_KEYS) {
    const v = k in patch ? patch[k] : (effective as Record<string, unknown>)[k];
    out[k] = v === null || v === undefined ? inherited[k] : v;
  }
  return out as unknown as WidgetFields;
}

/** The effective values with the built-in set under them (missing keys of an older server). */
export const withBuiltin = (e: FeedbackSettingsFields): WidgetFields => resolve(e, BUILTIN, {});

/** A stable option value from its label (`Very happy` → `very_happy`); "" when nothing usable is left. */
export function valueFromLabel(label: string): string {
  return label
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^[^a-z]+/, "")
    .replace(/_+$/, "")
    .slice(0, 32);
}

/** The texts each widget shows, in the order the studio lists them (keys of `@ket/ui`'s `Strings`). */
export const TEXT_KEYS: Record<Exclude<Widget, "banner">, string[]> = {
  feedback: ["trigger", "title", "subtitle", "message", "placeholder", "email", "send", "thanks"],
  crash: ["crashTitle", "crashSubtitle", "message", "placeholder", "send", "thanks"],
};

/** Locales the texts editor offers first (the widget's bundled ones); any BCP 47 tag can be added. */
export const LOCALES = ["en", "de", "fr", "es", "it"];

/** Emoji and the widget's built-in icon names, for the icon pickers. */
export const ICONS = [
  "💬",
  "👋",
  "🐞",
  "💡",
  "❤️",
  "⭐",
  "👍",
  "👎",
  "😞",
  "🙁",
  "😐",
  "🙂",
  "😀",
  "😍",
  "🎉",
  "🔥",
  "🤔",
  "😡",
  "✅",
  "❌",
  "📣",
  "🚀",
  "🛟",
  "✉️",
];

const SDK_VERSION = "0.1.0";

export interface SnippetInput {
  widget: Widget;
  host: string;
  pk: string;
  /** set when the look is pinned in code (it then wins over the dashboard's) */
  look?: Look | null;
}

const indent = (s: string, n: number) => s.replace(/\n/g, `\n${" ".repeat(n)}`);
/** A JS object literal: JSON with identifier keys unquoted. */
const lit = (v: unknown) =>
  JSON.stringify(v, null, 2).replace(/^(\s*)"([A-Za-z_$][\w$]*)":/gm, "$1$2:");

/** The `init` options of a widget, as source. */
function options(i: SnippetInput, pad: number): string {
  const look = i.look && Object.keys(i.look).length ? i.look : undefined;
  const lines = [`host: ${lit(i.host)},`];
  if (i.widget === "feedback")
    lines.push(
      `feedback: { widget: { trigger: true${look ? `, look: ${indent(lit(look), 2)}` : ""} } },`,
    );
  if (i.widget === "crash")
    lines.push(
      "crashes: true,",
      `feedback: { crashDialog: true${look ? `, widget: { look: ${lit(look)} }` : ""} },`,
    );
  return indent(lines.join("\n"), pad);
}

const banner = (i: SnippetInput, el: string, pad: number) =>
  indent(
    [
      "await ket.consent.ready;",
      "if (ket.consent.needsPrompt) {",
      `  ${el}`,
      '  const el = document.createElement("ket-consent-banner");',
      "  el.ket = ket;",
      ...(i.look ? [`  el.config = { look: ${indent(lit(i.look), 2)} };`] : []),
      "  document.body.append(el);",
      "}",
    ].join("\n"),
    pad,
  );

/** The snippets of the "Get code" dialog: a script tag, npm `@ket/js`, `@ket/react` and Next (`@ket/next`). */
export function snippets(i: SnippetInput): Record<"script" | "npm" | "react" | "next", string> {
  const pk = JSON.stringify(i.pk);
  const init = (pad: number) =>
    `const ket = init(${pk}, {\n${" ".repeat(pad + 2)}${options(i, pad + 2)}\n${" ".repeat(pad)}});`;
  const script =
    i.widget === "banner"
      ? [
          '<script type="module">',
          `  import { init } from "https://esm.sh/@ket/js@${SDK_VERSION}";`,
          `  ${init(2)}`,
          `  ${banner(i, `await import("https://esm.sh/@ket/ui@${SDK_VERSION}/consent-banner");`, 2)}`,
          "</script>",
        ]
      : [
          '<script type="module">',
          `  import { init } from "https://esm.sh/@ket/js@${SDK_VERSION}";`,
          `  ${init(2)}`,
          "</script>",
        ];
  const npm =
    i.widget === "banner"
      ? [
          'import { init } from "@ket/js";',
          "",
          init(0),
          banner(i, 'await import("@ket/ui/consent-banner");', 0),
        ]
      : ['import { init } from "@ket/js";', "", init(0)];
  const provider = (tag: string, pad: number) =>
    [
      `<${tag} apiKey=${pk} options={{`,
      `  ${options(i, 2)}`,
      "}}>",
      ...(i.widget === "banner" ? ["  <ConsentBanner />"] : []),
      "  {children}",
      `</${tag}>`,
    ]
      .join("\n")
      .replace(/\n/g, `\n${" ".repeat(pad)}`);
  const bannerImport =
    i.widget === "banner"
      ? ['import { KetConsentBanner } from "@ket/ui/consent-banner/react";']
      : [];
  // the banner reads the client from the provider, so it renders inside it
  const bannerComponent =
    i.widget === "banner"
      ? [
          "",
          "function ConsentBanner() {",
          `  return <KetConsentBanner ket={useKet()}${i.look ? ` config={{ look: ${indent(lit(i.look), 2)} }}` : ""} />;`,
          "}",
        ]
      : [];
  const react = [
    `import { KetProvider${i.widget === "banner" ? ", useKet" : ""} } from "@ket/react";`,
    ...bannerImport,
    "",
    "export function Providers({ children }: { children: React.ReactNode }) {",
    `  return (\n    ${provider("KetProvider", 4)}\n  );`,
    "}",
    ...bannerComponent,
  ];
  const next = [
    '"use client";',
    `import { KetNextProvider${i.widget === "banner" ? ", useKet" : ""} } from "@ket/next/client";`,
    ...bannerImport,
    "",
    "// app/providers.tsx, rendered by app/layout.tsx",
    "export function Providers({ children }: { children: React.ReactNode }) {",
    `  return (\n    ${provider("KetNextProvider", 4)}\n  );`,
    "}",
    ...bannerComponent,
  ];
  return {
    script: script.join("\n"),
    npm: npm.join("\n"),
    react: react.join("\n"),
    next: next.join("\n"),
  };
}
