// A rendered message (subject, preheader, render errors, then the HTML in a sandboxed frame or the text), with an
// optional click map (22 §6.1): each tracked link's click share drawn as a badge after the link, matched by URL in
// link order.
import { JsonInspector } from "@/components/ui/json-inspector";
import { t } from "@/lib/i18n";
import { previewDoc } from "@/lib/marketing";
import { cn } from "@/lib/utils";

export interface Rendered {
  subject?: string | null;
  preheader?: string | null;
  html?: string | null;
  text?: string | null;
  data?: unknown;
  errors?: { part?: string | null; message: string }[];
}

export interface ClickShare {
  url: string | null;
  share: number;
  unique_clicks: number;
}

const escapeAttr = (s: string) => s.replace(/&/g, "&amp;").replace(/"/g, "&quot;");

/**
 * The HTML with a share badge after each tracked link: links are taken in document order and each one is matched to
 * the first unused share with the same URL (the click token keeps the template's link order, 22 §6.1).
 * Exported for tests.
 */
export function withClickMap(html: string, shares: ClickShare[], color = "#4f46e5"): string {
  const left = shares.map((s) => ({ ...s, used: false }));
  return html.replace(
    /<a\b([^>]*?)\bhref\s*=\s*"([^"]*)"([^>]*)>([\s\S]*?)<\/a>/gi,
    (m, pre, href, post, body) => {
      const s = left.find((x) => !x.used && x.url === href.replace(/&amp;/g, "&"));
      if (!s) return m;
      s.used = true;
      const pct = `${Math.round(s.share * 1000) / 10}%`;
      const badge = `<span title="${escapeAttr(`${s.unique_clicks} unique clicks`)}" style="display:inline-block;margin-left:4px;padding:0 5px;border-radius:4px;background:${color};color:#fff;font:600 11px/16px system-ui,sans-serif;vertical-align:middle">${pct}</span>`;
      return `<a${pre}href="${href}"${post} style="outline:2px solid ${color};outline-offset:1px;border-radius:2px">${body}</a>${badge}`;
    },
  );
}

// the frame has none of the app's tokens: the badges take the theme's accent as a resolved value
const brandColor = () =>
  getComputedStyle(document.documentElement).getPropertyValue("--brand").trim() || undefined;

export function MessagePreview({
  preview: p,
  view,
  stale,
  clicks,
}: {
  preview: Rendered;
  view: "desktop" | "mobile" | "text";
  stale?: boolean;
  clicks?: ClickShare[];
}) {
  return (
    <div className={cn("flex min-w-0 flex-col transition-opacity", stale && "opacity-70")}>
      {(p.subject || p.preheader) && (
        <div className="flex min-w-0 flex-col gap-0.5 border-b px-4 py-3">
          {p.subject && <span className="truncate font-medium text-body">{p.subject}</span>}
          {p.preheader && (
            <span className="truncate text-meta text-muted-foreground">{p.preheader}</span>
          )}
        </div>
      )}
      {(p.errors?.length ?? 0) > 0 && (
        <ul className="flex flex-col gap-1 border-b px-4 py-3 text-meta text-destructive-foreground">
          {p.errors?.map((e) => (
            <li key={`${e.part}-${e.message}`}>{e.message}</li>
          ))}
        </ul>
      )}
      {p.data != null && !p.html && !p.text ? (
        <div className="p-4">
          <JsonInspector label={t("mk.preview_frame")} value={p.data} />
        </div>
      ) : view === "text" || !p.html ? (
        <pre className="max-h-[36rem] min-h-40 overflow-auto whitespace-pre-wrap break-words p-4 font-mono text-mono">
          {p.text ?? ""}
        </pre>
      ) : (
        <div className="flex justify-center bg-muted/40 p-4">
          <iframe
            title={t("mk.preview_frame")}
            // no scripts, forms or navigation inside a rendered message
            sandbox=""
            srcDoc={previewDoc(
              clicks?.length ? withClickMap(p.html, clicks, brandColor()) : p.html,
            )}
            className={cn(
              "h-[32rem] rounded-lg border",
              view === "mobile" ? "w-[375px] max-w-full" : "w-full",
            )}
          />
        </div>
      )}
    </div>
  );
}
