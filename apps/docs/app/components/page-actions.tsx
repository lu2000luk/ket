// Copy page and open in AI (30 §10.4): "Copy page" copies the markdown twin; its menu views the twin, copies its
// link, opens the page in the `DOCS_OPEN_IN` targets and shows the MCP client configs. With `DOCS_PUBLIC` off (the
// image behind an instance, unreachable for AI services) "Open in" copies the page and asks the reader to paste it.
// Needs JavaScript and the `markdown` switch; each control has its own switch (`copy`, `open_in`, `mcp`).
import {
  Check,
  ChevronDown,
  Copy,
  ExternalLink,
  FileText,
  Link as LinkIcon,
  Plug,
  X,
} from "lucide-react";
import {
  type KeyboardEvent,
  type ReactNode,
  type RefObject,
  useEffect,
  useRef,
  useState,
} from "react";
import { type Features, OPEN_IN, type OpenIn, openInPrompt } from "../features.ts";

const BASE = import.meta.env.BASE_URL;
const DEFAULT_OPEN_IN: OpenIn[] = [OPEN_IN.chatgpt, OPEN_IN.claude];

interface Config {
  features?: Partial<Features>;
  publicUrl?: string;
  public?: boolean;
  openIn?: OpenIn[];
}
const config = (): Config => (globalThis as { __KET_DOCS__?: Config }).__KET_DOCS__ ?? {};
const origin = () => (config().publicUrl || window.location.origin).replace(/\/+$/, "");

const focusRing =
  "outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background";

const twins = new Map<string, Promise<string>>();

/** Fetches the twin once per page; the menu prefetches it so "Open in" opens its tab while the click's user
 * activation still holds (Safari and strict Firefox block a popup opened after a slow fetch). */
function twin(href: string): Promise<string> {
  let p = twins.get(href);
  if (!p) {
    p = fetch(href).then((r) => {
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      return r.text();
    });
    p.catch(() => twins.delete(href));
    twins.set(href, p);
  }
  return p;
}

/** Copies the twin; ClipboardItem with a promise keeps the user gesture across the fetch (Safari). */
function copyMarkdown(href: string): Promise<void> {
  const text = () => twin(href);
  if (typeof ClipboardItem !== "undefined" && navigator.clipboard?.write)
    return navigator.clipboard.write([
      new ClipboardItem({
        "text/plain": text().then((t) => new Blob([t], { type: "text/plain" })),
      }),
    ]);
  return text().then((t) => navigator.clipboard.writeText(t));
}

function useFlash(): [boolean, () => void] {
  const [on, setOn] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  useEffect(() => () => clearTimeout(timer.current), []);
  return [
    on,
    () => {
      setOn(true);
      clearTimeout(timer.current);
      timer.current = setTimeout(() => setOn(false), 1500);
    },
  ];
}

function Snippet({ label, code }: { label: string; code: string }) {
  const [copied, flash] = useFlash();
  return (
    <div className="flex flex-col gap-1.5">
      <div className="flex items-center justify-between">
        <span className="font-medium text-meta text-muted-foreground">{label}</span>
        <button
          type="button"
          aria-label={copied ? "Copied" : `Copy ${label}`}
          title={`Copy ${label}`}
          onClick={() => void navigator.clipboard?.writeText(code).then(flash)}
          className={`inline-flex size-6 items-center justify-center rounded-sm text-muted-foreground hover:text-foreground ${focusRing}`}
        >
          {copied ? <Check size={14} /> : <Copy size={14} />}
        </button>
      </div>
      <pre className="overflow-x-auto rounded-lg border border-gray-400 bg-gray-100 px-3 py-2 font-mono text-[13px] leading-5">
        {code}
      </pre>
    </div>
  );
}

function McpDialog({ dialog }: { dialog: RefObject<HTMLDialogElement | null> }) {
  const [url, setUrl] = useState(`${BASE}mcp`);
  useEffect(() => setUrl(`${origin()}${BASE}mcp`), []);
  return (
    // biome-ignore lint/a11y/useKeyWithClickEvents: Esc closes natively
    <dialog
      ref={dialog}
      aria-labelledby="mcp-title"
      onClick={(e) => {
        if (e.target === e.currentTarget) e.currentTarget.close();
      }}
      className="search-dialog mx-auto mt-[min(12vh,96px)] mb-0 w-[560px] max-w-[calc(100vw-32px)] rounded-[12px] border border-popover-border bg-popover p-0 text-foreground backdrop:bg-black/30 dark:backdrop:bg-black/50"
    >
      <div className="flex items-center justify-between px-5 pt-4 pb-2">
        <h2 id="mcp-title" className="font-semibold text-section">
          Connect to MCP
        </h2>
        <button
          type="button"
          aria-label="Close"
          onClick={() => dialog.current?.close()}
          className={`inline-flex size-7 items-center justify-center rounded-lg text-muted-foreground hover:bg-gray-300 hover:text-foreground ${focusRing}`}
        >
          <X size={16} />
        </button>
      </div>
      <div className="flex flex-col gap-4 px-5 pb-5">
        <Snippet label="URL" code={url} />
        <Snippet label="Claude Code" code={`claude mcp add --transport http ket-docs ${url}`} />
        <Snippet
          label="Cursor, Claude Desktop"
          code={JSON.stringify({ mcpServers: { "ket-docs": { url } } }, null, 2)}
        />
        <Snippet
          label="VS Code"
          code={JSON.stringify({ servers: { "ket-docs": { type: "http", url } } }, null, 2)}
        />
      </div>
    </dialog>
  );
}

type Item = {
  id: string;
  label: string;
  icon: ReactNode;
  feature: keyof Features;
  run: () => void;
  separator?: boolean;
};

export function PageActions({ path, title }: { path: string; title: string }) {
  const mdHref = `${BASE}${path || "index"}.md`;
  const [cfg, setCfg] = useState<Config | null>(null);
  const [open, setOpen] = useState(false);
  const [copied, flash] = useFlash();
  const [failed, setFailed] = useState(false);
  const wrap = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const mcp = useRef<HTMLDialogElement>(null);

  useEffect(() => setCfg(config()), []);
  const on = (f: keyof Features) => cfg?.features?.[f] !== false;

  const copy = () => {
    setFailed(false);
    // a click from before the app: boot.js copied in that gesture
    const w = window as { ketCopy?: Promise<void> };
    const early = w.ketCopy;
    w.ketCopy = undefined;
    (early ?? copyMarkdown(mdHref)).then(flash, () => setFailed(true));
  };

  // `c` copies the page (30 §15)
  // biome-ignore lint/correctness/useExhaustiveDependencies: copy reads the current page through mdHref
  useEffect(() => {
    if (!on("copy") || !on("markdown")) return;
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.key !== "c" || e.metaKey || e.ctrlKey || e.altKey || e.defaultPrevented) return;
      const t = e.target as HTMLElement | null;
      if (t?.closest("input, textarea, select, [contenteditable=true], dialog[open]")) return;
      if (window.getSelection()?.toString()) return;
      copy();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [mdHref, cfg]);

  // outside pointer closes
  // biome-ignore lint/correctness/useExhaustiveDependencies: the prefetch reads the page and config current at open
  useEffect(() => {
    if (!open) return;
    const onDown = (e: PointerEvent) => {
      if (!wrap.current?.contains(e.target as Node)) setOpen(false);
    };
    document.addEventListener("pointerdown", onDown);
    if (cfg?.public !== true && on("open_in") && on("markdown")) twin(mdHref).catch(() => {});
    menu.current?.querySelector<HTMLElement>("[role=menuitem]")?.focus();
    return () => document.removeEventListener("pointerdown", onDown);
  }, [open]);

  const targets = cfg?.openIn ?? DEFAULT_OPEN_IN;
  const items: Item[] = [
    {
      id: "view",
      label: "View as markdown",
      icon: <FileText size={16} />,
      feature: "markdown",
      run: () => window.open(mdHref, "_blank", "noopener"),
    },
    {
      id: "link",
      label: "Copy markdown link",
      icon: <LinkIcon size={16} />,
      feature: "markdown",
      run: () => void navigator.clipboard?.writeText(`${origin()}${mdHref}`).then(flash),
    },
    ...targets.map(
      (t, i): Item => ({
        id: `open-${t.name}`,
        label: `Open in ${t.name}`,
        icon: <ExternalLink size={16} />,
        feature: "open_in",
        separator: i === 0,
        run: () => {
          const isPublic = cfg?.public === true;
          const go = () =>
            window.open(
              t.url + encodeURIComponent(openInPrompt(`${origin()}${mdHref}`, title, isPublic)),
              "_blank",
              "noopener",
            );
          // copy before the new tab takes focus (the clipboard needs a focused document)
          if (isPublic) go();
          else
            copyMarkdown(mdHref).then(go, () => {
              setFailed(true);
              go();
            });
        },
      }),
    ),
    {
      id: "mcp",
      label: "Connect to MCP",
      icon: <Plug size={16} />,
      feature: "mcp",
      separator: true,
      run: () => mcp.current?.showModal(),
    },
  ];
  const shown = cfg ? items.filter((i) => on(i.feature)) : items;

  if (cfg && !on("markdown")) return null;

  const onMenuKey = (e: KeyboardEvent<HTMLDivElement>) => {
    const all = [...(menu.current?.querySelectorAll<HTMLElement>("[role=menuitem]") ?? [])].filter(
      (el) => el.offsetParent !== null,
    );
    const i = all.indexOf(document.activeElement as HTMLElement);
    const to =
      e.key === "ArrowDown"
        ? all[(i + 1) % all.length]
        : e.key === "ArrowUp"
          ? all[(i - 1 + all.length) % all.length]
          : e.key === "Home"
            ? all[0]
            : e.key === "End"
              ? all[all.length - 1]
              : null;
    if (to) {
      e.preventDefault();
      to.focus();
    } else if (e.key === "Escape") {
      e.preventDefault();
      setOpen(false);
      trigger.current?.focus();
    } else if (e.key === "Tab") setOpen(false);
  };

  const btn = `inline-flex h-7 items-center gap-1.5 border border-gray-400 bg-background text-body text-foreground hover:bg-gray-200 ${focusRing}`;
  return (
    <div
      ref={wrap}
      data-js=""
      data-feature="markdown"
      className="relative float-right mt-1 ml-4 flex"
    >
      <button
        type="button"
        data-feature="copy"
        data-copy-page={mdHref}
        onClick={copy}
        title="Copy page (C)"
        className={`${btn} rounded-l-lg px-2.5`}
      >
        {copied ? (
          <Check size={16} className="text-muted-foreground" />
        ) : (
          <Copy size={16} className="text-muted-foreground" />
        )}
        <span aria-live="polite">{failed ? "Copy failed" : copied ? "Copied" : "Copy page"}</span>
      </button>
      {shown.length > 0 && (
        <button
          ref={trigger}
          type="button"
          aria-label="More page actions"
          title="More page actions"
          aria-haspopup="menu"
          aria-expanded={open}
          onClick={() => setOpen(!open)}
          onKeyDown={(e) => {
            if (e.key === "ArrowDown") {
              e.preventDefault();
              setOpen(true);
            }
          }}
          // CSS, not state: with "Copy page" switched off the look is right before the app starts
          className={`${btn} -ml-px rounded-r-lg px-1.5 [html[data-f-copy=off]_&]:ml-0 [html[data-f-copy=off]_&]:rounded-lg [html[data-f-copy=off]_&]:px-2.5`}
        >
          <span className="hidden [html[data-f-copy=off]_&]:inline">Page</span>
          <ChevronDown size={16} className="text-muted-foreground" />
        </button>
      )}
      {open && (
        <div
          ref={menu}
          role="menu"
          aria-label="Page actions"
          tabIndex={-1}
          onKeyDown={onMenuKey}
          className="menu-pop absolute top-full right-0 z-20 mt-1 flex w-max min-w-[200px] max-w-[320px] flex-col rounded-xl border border-popover-border bg-popover p-1 text-foreground"
        >
          {shown.map((item) => (
            <div key={item.id} data-feature={item.feature.replace("_", "-")} className="contents">
              {item.separator && <hr className="-mx-1 my-1 border-gray-400" />}
              <button
                type="button"
                role="menuitem"
                tabIndex={-1}
                onClick={() => {
                  setOpen(false);
                  item.run();
                }}
                className="flex h-7 items-center gap-2 rounded-sm px-2 text-left text-body outline-none hover:bg-sidebar-accent focus-visible:bg-sidebar-accent [&>svg]:text-muted-foreground hover:[&>svg]:text-foreground focus-visible:[&>svg]:text-foreground"
              >
                {item.icon}
                {item.label}
              </button>
            </div>
          ))}
        </div>
      )}
      <McpDialog dialog={mcp} />
    </div>
  );
}
