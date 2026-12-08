// Live preview of an in-app message in the SDK's own renderer (`@ket/js/in-app` `render`, 05 §11.6): the message is
// drawn into a framed stage instead of the page. `contain: paint` makes the stage the containing block of the
// renderer's `position: fixed` cards, so a modal centers in the stage and the scrim covers only it.
import { useEffect, useRef, useState } from "react";
import { t } from "@/lib/i18n";
import type { InAppKind, InAppSpec } from "@/lib/marketing";
import { cn } from "@/lib/utils";

type Renderer = typeof import("@ket/js/in-app");

const ANCHOR = "ket-iam-preview-anchor";

export function InAppPreview({
  kind,
  spec,
  messageKey,
  className,
}: {
  kind: InAppKind;
  spec: InAppSpec;
  messageKey: string;
  className?: string;
}) {
  const stage = useRef<HTMLElement>(null);
  const anchor = useRef<HTMLSpanElement>(null);
  const [sdk, setSdk] = useState<Renderer | null>(null);
  const [shown, setShown] = useState(true);
  const rendered = kind !== "survey" && kind !== "custom";

  useEffect(() => {
    let live = true;
    void import("@ket/js/in-app").then((m) => live && setSdk(m));
    return () => {
      live = false;
    };
  }, []);

  // biome-ignore lint/correctness/useExhaustiveDependencies: re-rendered whenever the message changes (JSON compare)
  useEffect(() => {
    const el = stage.current;
    if (!sdk || !el || !rendered || !shown) return;
    const content = { ...(spec.content ?? {}) } as Record<string, unknown>;
    if (kind === "tooltip") content.anchor = `#${ANCHOR}`;
    const dark = document.documentElement.classList.contains("dark");
    const prev = document.activeElement;
    const r = sdk.render(
      {
        id: "preview",
        key: messageKey,
        version: 0,
        kind,
        content,
        priority: spec.priority ?? 0,
      },
      { container: el, colorScheme: dark ? "dark" : "light" },
      { click: () => setShown(false), dismiss: () => setShown(false), closed: () => {} },
    );
    // the renderer focuses a modal (right in an app); in the editor focus stays where the member is typing
    const host = el.querySelector("[data-ket-in-app]");
    const inside = host?.shadowRoot?.activeElement;
    if (inside instanceof HTMLElement) {
      if (prev instanceof HTMLElement && prev !== document.body && prev.isConnected) prev.focus();
      else inside.blur();
    }
    // the renderer places tooltips in viewport coordinates; inside the stage they go under the anchor
    if (kind === "tooltip" && anchor.current) {
      const card = el
        .querySelector("[data-ket-in-app]")
        ?.shadowRoot?.querySelector<HTMLElement>(".card");
      if (card) {
        card.style.left = `${anchor.current.offsetLeft}px`;
        card.style.top = `${anchor.current.offsetTop + anchor.current.offsetHeight + 8}px`;
      }
    }
    return () => r?.close();
  }, [sdk, kind, JSON.stringify(spec), messageKey, shown, rendered]);

  return (
    <div className={cn("flex min-w-0 flex-col gap-2", className)}>
      <section
        ref={stage}
        aria-label={t("mk.preview_stage")}
        // the stage stands in for the app's page: a quiet mock layout behind the message
        className="relative h-[22rem] overflow-hidden rounded-xl border bg-muted/50 [contain:paint]"
      >
        <div aria-hidden className="flex flex-col gap-3 p-6">
          <span ref={anchor} id={ANCHOR} className="h-7 w-24 rounded-lg bg-muted-foreground/25" />
          <span className="h-3 w-3/5 rounded-sm bg-muted-foreground/15" />
          <span className="h-3 w-2/5 rounded-sm bg-muted-foreground/15" />
          <span className="h-24 w-full rounded-xl bg-muted-foreground/15" />
          <span className="h-3 w-1/2 rounded-sm bg-muted-foreground/15" />
        </div>
        {!rendered && (
          <div className="absolute inset-0 grid place-items-center p-6 text-center text-meta text-muted-foreground">
            {kind === "survey" ? t("mk.preview_survey") : t("mk.preview_custom")}
          </div>
        )}
      </section>
      {!shown && (
        <button
          type="button"
          className="self-start text-meta text-muted-foreground underline-offset-2 hover:text-foreground hover:underline"
          onClick={() => setShown(true)}
        >
          {t("mk.preview_show_again")}
        </button>
      )}
    </div>
  );
}
