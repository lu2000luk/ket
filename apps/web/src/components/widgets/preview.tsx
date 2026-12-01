// The widget studio's live preview: the real SDK widgets (`@ket/ui`: the feedback widget, its crash dialog mode, the
// consent banner) rendered with the edited settings on a light and a dark sample page, rebuilt as you edit. Each
// frame is `inert` (the widget never takes focus from the editor) and has a transform, so the widgets' fixed layers
// stay inside it.
import { useEffect, useRef } from "react";
import { t } from "@/lib/i18n";
import type { Look, Widget, WidgetFields } from "@/lib/widgets";

export interface PreviewProps {
  widget: Widget;
  fields: WidgetFields;
  locale: string;
  /** the feedback widget's dialog open, or only its trigger */
  open: boolean;
  /** the env's banner config (texts, layout, purposes), when readable */
  banner?: Record<string, unknown> | null;
}

// a sample page in the customer's light and dark: deliberately not the dashboard's own tokens
const PAGES = {
  light: { bg: "#ffffff", line: "#e5e7eb", ink: "#d1d5db" },
  dark: { bg: "#0f1115", line: "#262a33", ink: "#353b47" },
} as const;

export function WidgetPreview(p: PreviewProps) {
  return (
    <div className="grid min-w-0 gap-3 xl:grid-cols-2">
      <Frame {...p} page="light" />
      <Frame {...p} page="dark" />
    </div>
  );
}

function Frame({
  widget,
  fields,
  locale,
  open,
  banner,
  page,
}: PreviewProps & { page: "light" | "dark" }) {
  const ref = useRef<HTMLDivElement>(null);
  const look: Look = fields.look ?? {};
  // "auto" follows the page; light or dark is pinned
  const scheme = look.scheme === "dark" || look.scheme === "light" ? look.scheme : page;
  const key = JSON.stringify([widget, fields, locale, open, banner, scheme]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `key` is the serialized input
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    // the dialog focuses itself; `inert` stops that, and where inert is missing focus goes back to
    // whatever had it at that moment (not what had it when the preview started: the user moves on)
    // (only to a page element: bouncing into another widget's shadow root, e.g. the other frame's, never ends)
    const bounce = (ev: FocusEvent) => {
      const back = ev.relatedTarget;
      if (back instanceof HTMLElement && back.getRootNode() === document) back.focus();
    };
    el.addEventListener("focusin", bounce);
    let cleanup = () => {};
    let gone = false;
    const timer = setTimeout(() => {
      if (widget === "banner") {
        void import("@ket/ui/consent-banner").then((m) => {
          if (gone) return;
          m.define(); // the package's side-effect registration is tree-shaken from this import
          const b = document.createElement("ket-consent-banner");
          b.setAttribute("force", "");
          b.setAttribute("locale", locale);
          b.config = { ...banner, show: true, look: { ...look, scheme } };
          el.append(b);
          cleanup = () => b.remove();
        });
        return;
      }
      void import("@ket/ui/feedback").then((m) => {
        if (gone) return;
        const cfg = {
          version: "",
          kinds: fields.kinds,
          sentimentOptions: fields.sentiment_options.map((o) => ({
            ...o,
            icon: o.icon ?? undefined,
          })),
          emailField: fields.email_field,
          screenshots: fields.screenshots,
          consentText: fields.consent_text,
          look: null,
        };
        const w = m.createFeedbackWidget(
          { config: async () => cfg, send: async () => ({ id: null, duplicate: false }) },
          { container: el, trigger: true, look, colorScheme: scheme, locale },
        );
        if (open) void w.open(widget === "crash" ? { mode: "crash" } : {});
        cleanup = () => {
          // closing gives focus back to what had it at open(): keep it where the user is now
          const now = document.activeElement;
          w.destroy();
          if (now instanceof HTMLElement && document.activeElement !== now) now.focus();
        };
      });
    }, 80);
    return () => {
      gone = true;
      clearTimeout(timer);
      el.removeEventListener("focusin", bounce);
      cleanup();
    };
  }, [key]);
  const c = PAGES[page];
  return (
    <figure className="flex min-w-0 flex-col gap-2">
      <figcaption className="text-meta text-muted-foreground">
        {page === "light" ? t("widgets.page_light") : t("widgets.page_dark")}
      </figcaption>
      <div
        ref={ref}
        inert
        data-testid={`preview-${page}`}
        className="relative h-[620px] overflow-hidden rounded-xl border [transform:translateZ(0)]"
        style={{ background: c.bg }}
      >
        {/* a sample page under the widget */}
        <div aria-hidden className="flex flex-col gap-3 p-5">
          <div className="h-3 w-24 rounded-full" style={{ background: c.ink }} />
          <div className="mt-2 h-2 w-3/4 rounded-full" style={{ background: c.line }} />
          <div className="h-2 w-2/3 rounded-full" style={{ background: c.line }} />
          <div className="h-2 w-1/2 rounded-full" style={{ background: c.line }} />
          <div className="mt-3 h-24 rounded-lg" style={{ background: c.line }} />
        </div>
      </div>
    </figure>
  );
}
