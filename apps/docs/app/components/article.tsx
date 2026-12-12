import {
  type KeyboardEvent,
  lazy,
  type MouseEvent,
  Suspense,
  useEffect,
  useRef,
  useState,
} from "react";
import { createPortal } from "react-dom";
import { useNavigate } from "react-router";
import type { PanelSpec } from "../tryit/panel.tsx";

// the try-it panel and the mock load with the first panel a reader opens (30 §8.1)
const Panel = lazy(() => import("../tryit/panel.tsx"));

interface OpenPanel {
  box: HTMLElement;
  spec: PanelSpec;
  key: number;
}
let panelSeq = 0;

/** What a try-it slot asks for: an Op (page or `tryit op=` fence, whose body is the request to start from) or a
 * toolset. */
function specOf(box: HTMLElement): PanelSpec {
  const op = box.dataset.op ?? box.dataset.tryitOp;
  let prefill: PanelSpec["prefill"];
  if (box.dataset.tryitOp) {
    try {
      const v = JSON.parse(box.querySelector("pre")?.textContent ?? "");
      if (v && typeof v === "object" && !Array.isArray(v)) prefill = v;
    } catch {
      // not JSON: the Op's example stands
    }
  }
  return { op, toolset: box.dataset.toolset, prefill };
}

const BASE = import.meta.env.BASE_URL;
/** the two-column reference layout (app.css `.ref-split`) */
const WIDE = "(min-width: 1280px)";

function copyCode(button: HTMLElement) {
  const figure = button.closest("figure");
  const pre = figure?.querySelector<HTMLElement>(
    '[role="tabpanel"]:not([hidden]) pre, :scope > pre',
  );
  if (!pre) return;
  void navigator.clipboard?.writeText((pre.textContent ?? "").replace(/\n$/, "")).then(() => {
    button.dataset.copied = "";
    button.setAttribute("aria-label", "Copied");
    setTimeout(() => {
      delete button.dataset.copied;
      button.setAttribute("aria-label", "Copy code");
    }, 1500);
  });
}

function selectTab(tab: HTMLElement, focus = false) {
  const list = tab.closest('[role="tablist"]');
  const figure = tab.closest("figure");
  if (!list || !figure) return;
  for (const t of list.querySelectorAll<HTMLElement>('[role="tab"]')) {
    const on = t === tab;
    t.setAttribute("aria-selected", String(on));
    t.tabIndex = on ? 0 : -1;
    const panel = figure.querySelector<HTMLElement>(
      `#${CSS.escape(t.getAttribute("aria-controls") ?? "")}`,
    );
    if (panel) panel.hidden = !on;
  }
  if (focus) tab.focus();
}

/** The page's prerendered HTML; copy buttons, code tabs and internal links work through one delegated handler each
 * (the HTML is built once at build time, 30 §5.1, and ships as a string, not as a React tree). */
export function Article({ html }: { html: string }) {
  const navigate = useNavigate();
  const [panels, setPanels] = useState<OpenPanel[]>([]);
  const ref = useRef<HTMLElement>(null);
  // a new page drops the panels of the old one; on wide screens a reference page's panel starts open in its
  // column (30 §7: fields left, try-it right), which also starts the mock
  // biome-ignore lint/correctness/useExhaustiveDependencies: html is the page identity
  useEffect(() => {
    const boxes =
      ref.current && window.matchMedia(WIDE).matches
        ? [...ref.current.querySelectorAll<HTMLElement>(".ref-aside [data-tryit]")]
        : [];
    for (const box of boxes) box.dataset.open = "";
    setPanels(boxes.map((box) => ({ box, spec: specOf(box), key: ++panelSeq })));
  }, [html]);

  const close = (box: HTMLElement) => {
    delete box.dataset.open;
    setPanels((ps) => ps.filter((p) => p.box !== box));
    box.querySelector<HTMLElement>("[data-tryit-open]")?.focus();
  };

  const onClick = (e: MouseEvent<HTMLElement>) => {
    const t = e.target as Element;
    const opener = t.closest<HTMLElement>("button[data-tryit-open]");
    if (opener) {
      const box = opener.closest<HTMLElement>("[data-tryit]");
      if (box && box.dataset.open === undefined) {
        box.dataset.open = "";
        setPanels((ps) => [...ps, { box, spec: specOf(box), key: ++panelSeq }]);
      }
      return;
    }
    const copy = t.closest<HTMLElement>("button[data-copy]");
    if (copy) return copyCode(copy);
    const tab = t.closest<HTMLElement>('[role="tab"]');
    if (tab) return selectTab(tab);
    const a = t.closest("a[href]") as HTMLAnchorElement | null;
    if (
      !a ||
      e.defaultPrevented ||
      e.button !== 0 ||
      e.metaKey ||
      e.ctrlKey ||
      e.shiftKey ||
      e.altKey
    )
      return;
    if (a.target || a.hasAttribute("download")) return;
    const url = new URL(a.href, window.location.href);
    if (url.origin !== window.location.origin || !`${url.pathname}/`.startsWith(BASE)) return;
    // twins and published files are documents, not pages
    if (url.pathname.endsWith(".md") || url.pathname.startsWith(`${BASE}_files/`)) return;
    if (url.pathname === window.location.pathname && url.hash) return;
    e.preventDefault();
    navigate(url.pathname.slice(BASE.length - 1) + url.search + url.hash);
  };

  const onKeyDown = (e: KeyboardEvent<HTMLElement>) => {
    const tab = (e.target as Element).closest<HTMLElement>('[role="tab"]');
    if (!tab) return;
    const tabs = [...(tab.parentElement?.querySelectorAll<HTMLElement>('[role="tab"]') ?? [])];
    const i = tabs.indexOf(tab);
    const to =
      e.key === "ArrowRight"
        ? tabs[(i + 1) % tabs.length]
        : e.key === "ArrowLeft"
          ? tabs[(i - 1 + tabs.length) % tabs.length]
          : e.key === "Home"
            ? tabs[0]
            : e.key === "End"
              ? tabs[tabs.length - 1]
              : null;
    if (!to) return;
    e.preventDefault();
    selectTab(to, true);
  };

  return (
    <>
      <article
        ref={ref}
        className="prose"
        onClick={onClick}
        onKeyDown={onKeyDown}
        // biome-ignore lint/security/noDangerouslySetInnerHtml: built at build time from the repo's markdown, raw HTML limited to an allowlist (content/markdown.ts)
        dangerouslySetInnerHTML={{ __html: html }}
      />
      {panels.map((p) =>
        createPortal(
          <Suspense fallback={<div className="tryit-panel tp-loading" aria-busy="true" />}>
            <Panel spec={p.spec} onClose={() => close(p.box)} />
          </Suspense>,
          p.box,
          String(p.key),
        ),
      )}
    </>
  );
}
