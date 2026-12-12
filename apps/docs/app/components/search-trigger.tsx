// The search trigger and its shortcuts (30 §9). The dialog (search.tsx) stays out of the initial bundle: it is
// fetched on hover or focus of the trigger, or on the first `⌘K` / `/`. Without JavaScript the trigger is a link to
// the server's search page.
import { Search } from "lucide-react";
import { lazy, Suspense, useEffect, useState } from "react";
import type { Tab } from "../content/types.ts";
import type { SearchRequest } from "./search.tsx";

const loadDialog = () => import("./search.tsx");
const SearchDialog = lazy(() => loadDialog().then((m) => ({ default: m.SearchDialog })));

const focusRing =
  "outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background";

export function SearchTrigger(props: {
  version: string;
  prefix?: string;
  tabs: Tab[];
  pageHref: string | null;
}) {
  const [request, setRequest] = useState<SearchRequest | null>(null);
  const [mac, setMac] = useState<boolean | null>(null);

  useEffect(() => setMac(/Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent)), []);

  // `⌘K` / `Ctrl K` anywhere toggles, `/` opens when not typing
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.defaultPrevented) return;
      if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "k") {
        e.preventDefault();
        setRequest({ toggle: true });
        return;
      }
      if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey) return;
      const t = e.target as HTMLElement | null;
      if (t?.closest("input, textarea, select, [contenteditable=true], dialog[open]")) return;
      e.preventDefault();
      setRequest({ toggle: false });
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const prefetch = () =>
    void loadDialog()
      .then((m) => m.loadEngine(props.version))
      .catch(() => {});
  const common = {
    "data-feature": "search",
    onPointerEnter: prefetch,
    onFocus: prefetch,
    onClick: (e: { preventDefault: () => void }) => {
      e.preventDefault();
      setRequest({ toggle: false });
    },
  };
  const body = (
    <>
      <Search size={16} aria-hidden className="shrink-0" />
      <span className="hidden flex-1 text-left lg:inline">Search</span>
      {mac !== null && (
        <kbd className="hidden h-5 items-center rounded-sm border border-gray-400 px-1.5 font-sans text-[11px] lg:inline-flex">
          {mac ? "⌘K" : "Ctrl K"}
        </kbd>
      )}
    </>
  );
  // the static target has no search page: without JavaScript there is nothing to open
  const nojs = props.pageHref ? "" : "[html:not(.js)_&]:hidden ";
  const cls = `${nojs}inline-flex h-8 shrink-0 items-center gap-2 rounded-lg text-body text-muted-foreground transition-colors hover:text-foreground max-lg:w-8 max-lg:justify-center max-lg:hover:bg-gray-300 lg:w-[220px] lg:border lg:border-gray-400 lg:pr-1.5 lg:pl-2.5 lg:hover:bg-gray-200 ${focusRing}`;
  return (
    <>
      {/* without JavaScript the link opens the server's search page; with it, the dialog */}
      {props.pageHref ? (
        <a
          href={props.pageHref}
          aria-label="Search"
          aria-keyshortcuts="Meta+K Control+K /"
          className={cls}
          {...common}
        >
          {body}
        </a>
      ) : (
        <button
          type="button"
          aria-label="Search"
          aria-keyshortcuts="Meta+K Control+K /"
          className={cls}
          {...common}
        >
          {body}
        </button>
      )}
      {request && (
        <Suspense fallback={null}>
          <SearchDialog
            version={props.version}
            prefix={props.prefix}
            tabs={props.tabs}
            request={request}
          />
        </Suspense>
      )}
    </>
  );
}
