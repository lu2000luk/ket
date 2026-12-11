// Search (30 §9): the `⌘K` / `/` dialog over the version's index, loaded on first open (prefetched on hover or focus
// of the trigger), results grouped by kind with the tab as a chip, tab and kind filters, keyboard, recent searches
// and "Ask AI". Without JavaScript the trigger is a link to the server's search page.
import { History, MessageSquare, Search, X } from "lucide-react";
import {
  type KeyboardEvent,
  type ReactNode,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
} from "react";
import { useNavigate } from "react-router";
import type { SearchIndex } from "../content/search.ts";
import {
  hitTo,
  KIND_LABEL,
  SEARCH_KINDS,
  type SearchHit,
  type SearchKind,
} from "../content/search-kinds.ts";
import type { Tab } from "../content/types.ts";
import { OPEN_IN } from "../features.ts";

const BASE = import.meta.env.BASE_URL;
const RECENT_KEY = "ket-docs:recent-searches";
const RECENT_MAX = 6;

const focusRing =
  "outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background";

type Engine = { index: SearchIndex; run: typeof import("../content/search.ts").runSearch };
const engines = new Map<string, Promise<Engine>>();

/** The index of `version` and the search code, fetched once per version (a failure is retried on the next open). */
export function loadEngine(version: string): Promise<Engine> {
  let engine = engines.get(version);
  if (engine) return engine;
  engine = Promise.all([
    import("../content/search.ts"),
    fetch(`${BASE}_search/${encodeURIComponent(version)}.json`).then((r) => {
      if (!r.ok) throw new Error(`search index ${r.status}`);
      return r.text();
    }),
  ]).then(([m, json]) => ({ index: m.loadIndex(json), run: m.runSearch }));
  engine.catch(() => engines.delete(version));
  engines.set(version, engine);
  return engine;
}

function readRecent(): string[] {
  try {
    const v = JSON.parse(localStorage.getItem(RECENT_KEY) ?? "[]");
    return Array.isArray(v) ? v.filter((x) => typeof x === "string").slice(0, RECENT_MAX) : [];
  } catch {
    return [];
  }
}
function writeRecent(list: string[]) {
  try {
    if (list.length) localStorage.setItem(RECENT_KEY, JSON.stringify(list));
    else localStorage.removeItem(RECENT_KEY);
  } catch {
    // storage blocked: recent searches last for this page only
  }
}

const reEscape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** `text` with the matched terms marked (word starts, case-insensitive). */
export function Highlighted({ text, terms }: { text: string; terms: string[] }) {
  const words = [...new Set(terms.filter((t) => t.length > 1))].sort((a, b) => b.length - a.length);
  if (!words.length) return <>{text}</>;
  const re = new RegExp(`(?<![\\p{L}\\p{N}])(${words.map(reEscape).join("|")})`, "giu");
  const out: ReactNode[] = [];
  let last = 0;
  for (const m of text.matchAll(re)) {
    const at = m.index ?? 0;
    if (at > last) out.push(text.slice(last, at));
    out.push(<mark key={at}>{m[0]}</mark>);
    last = at + m[0].length;
  }
  out.push(text.slice(last));
  return <>{out}</>;
}

/** Hits grouped by kind, groups in the order of their best hit. */
export function groupHits(hits: SearchHit[]): [SearchKind, SearchHit[]][] {
  const groups = new Map<SearchKind, SearchHit[]>();
  for (const h of hits) groups.set(h.kind, [...(groups.get(h.kind) ?? []), h]);
  return [...groups];
}

/** Ops, hooks, env vars and the like are identifiers: they read in mono. */
export const isCodeKind = (k: SearchKind) => k !== "page" && k !== "toolset";

/** One hit's text: the title, then the page it is on (for a section) and the snippet. */
export function HitText({ hit, tabTitle }: { hit: SearchHit; tabTitle?: string }) {
  const context = hit.anchor && hit.page !== hit.title && !isCodeKind(hit.kind) ? hit.page : "";
  return (
    <>
      <span className="flex min-w-0 flex-1 flex-col gap-0.5">
        <span
          className={`truncate font-medium text-foreground ${isCodeKind(hit.kind) ? "font-mono text-[12.5px]" : "text-body"}`}
        >
          <Highlighted text={hit.title} terms={hit.terms} />
        </span>
        {(context || hit.snippet) && (
          <span className="hit-snippet truncate text-meta text-muted-foreground">
            {context && <span className="text-foreground/80">{context} · </span>}
            <Highlighted text={hit.snippet} terms={hit.terms} />
          </span>
        )}
      </span>
      {tabTitle && (
        <span className="hidden shrink-0 text-meta text-muted-foreground sm:inline">
          {tabTitle}
        </span>
      )}
    </>
  );
}

type Item =
  | { type: "hit"; hit: SearchHit }
  | { type: "recent"; q: string }
  | { type: "ask"; name: string; url: string };

// "Open in" targets (30 §10.4): `DOCS_OPEN_IN` through `_config.js`, ChatGPT and Claude by default
const ASK = [OPEN_IN.chatgpt, OPEN_IN.claude];

function config(): {
  features?: Record<string, boolean>;
  publicUrl?: string;
  public?: boolean;
  openIn?: { name: string; url: string }[];
} {
  return (globalThis as { __KET_DOCS__?: ReturnType<typeof config> }).__KET_DOCS__ ?? {};
}

const selectCls = `h-7 min-w-0 rounded-lg border border-gray-400 bg-transparent pr-6 pl-2 text-meta text-muted-foreground hover:text-foreground ${focusRing}`;

export function SearchDialog(props: {
  version: string;
  /** the version's URL prefix (`v/1.2`): hits open inside it */
  prefix?: string;
  tabs: Tab[];
  pageHref: string | null;
}) {
  const navigate = useNavigate();
  const ref = useRef<HTMLDialogElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const listId = useId();
  const [q, setQ] = useState("");
  const [tab, setTab] = useState("");
  const [kind, setKind] = useState<SearchKind | "">("");
  const [active, setActive] = useState(0);
  const [eng, setEng] = useState<Engine | null>(null);
  const [failed, setFailed] = useState(false);
  const [recent, setRecent] = useState<string[]>([]);
  const [mac, setMac] = useState<boolean | null>(null);

  useEffect(() => setMac(/Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent)), []);

  const show = () => {
    setRecent(readRecent());
    setActive(0);
    // showModal focuses the first control, the input; its text is selected so typing replaces it
    ref.current?.showModal();
    input.current?.select();
    setFailed(false);
    loadEngine(props.version).then(setEng, () => setFailed(true));
  };
  const hide = () => ref.current?.close();

  // `⌘K` / `Ctrl K` anywhere, `/` when not typing (30 §9)
  // biome-ignore lint/correctness/useExhaustiveDependencies: show reads the latest props through refs and setters
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.defaultPrevented) return;
      if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "k") {
        e.preventDefault();
        if (ref.current?.open) hide();
        else show();
        return;
      }
      if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey) return;
      const t = e.target as HTMLElement | null;
      if (t?.closest("input, textarea, select, [contenteditable=true], dialog[open]")) return;
      e.preventDefault();
      show();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [props.version]);

  const hits = useMemo(
    () =>
      eng && q.trim()
        ? eng.run(eng.index, q, { tab: tab || null, kind: kind || null, limit: 30 })
        : [],
    [eng, q, tab, kind],
  );
  const groups = useMemo(() => groupHits(hits), [hits]);
  // once the index answered, so Enter never opens an AI target while results are still loading
  const askOn =
    Boolean(eng || failed) && config().features?.open_in !== false && q.trim().length > 0;
  const items: Item[] = useMemo(() => {
    if (!q.trim()) return recent.map((r) => ({ type: "recent", q: r }) as Item);
    const out: Item[] = groups.flatMap(([, hs]) => hs.map((hit) => ({ type: "hit", hit }) as Item));
    if (askOn) {
      const docs = `${(config().publicUrl || window.location.origin).replace(/\/$/, "")}${BASE}llms.txt`;
      // a site AI services cannot reach (the image behind an instance) sends the question alone
      const prompt =
        config().public === false
          ? `A question about Ket, the self-hosted product analytics platform: ${q.trim()}`
          : `Read the Ket docs (${docs}) and answer: ${q.trim()}`;
      for (const a of config().openIn ?? ASK)
        out.push({ type: "ask", name: a.name, url: a.url + encodeURIComponent(prompt) });
    }
    return out;
  }, [q, recent, groups, askOn]);

  useEffect(() => {
    if (active >= items.length) setActive(Math.max(0, items.length - 1));
  }, [items.length, active]);
  useEffect(() => {
    document.getElementById(`${listId}-${active}`)?.scrollIntoView({ block: "nearest" });
  }, [active, listId]);

  const remember = (query: string) => {
    const v = query.trim();
    if (!v) return;
    const next = [v, ...readRecent().filter((r) => r !== v)].slice(0, RECENT_MAX);
    writeRecent(next);
    setRecent(next);
  };
  const choose = (item: Item | undefined) => {
    if (!item) return;
    if (item.type === "recent") {
      setQ(item.q);
      setActive(0);
      input.current?.focus();
      return;
    }
    remember(q);
    if (item.type === "ask") window.open(item.url, "_blank", "noopener");
    else navigate(hitTo(item.hit, props.prefix));
    hide();
  };

  const onKeyDown = (e: KeyboardEvent<HTMLInputElement>) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (!items.length) return;
      const d = e.key === "ArrowDown" ? 1 : -1;
      setActive((a) => (a + d + items.length) % items.length);
    } else if (e.key === "Escape") {
      // a search input would clear itself first; Esc closes at once
      e.preventDefault();
      hide();
    } else if (e.key === "Enter" && !e.nativeEvent.isComposing) {
      e.preventDefault();
      choose(items[active]);
    }
  };

  const tabTitle = (path: string) => props.tabs.find((t) => t.path === path)?.title;
  const optionId = (i: number) => `${listId}-${i}`;
  let i = -1;
  const row = (item: Item, key: string, children: ReactNode) => {
    const n = ++i;
    return (
      // biome-ignore lint/a11y/useKeyWithClickEvents: options are chosen from the input (arrows and Enter)
      <div
        key={key}
        id={optionId(n)}
        role="option"
        tabIndex={-1}
        aria-selected={n === active}
        onMouseMove={() => n !== active && setActive(n)}
        onClick={() => choose(item)}
        className="flex min-h-10 cursor-pointer items-center gap-3 rounded-lg px-2.5 py-2 aria-selected:bg-gray-300"
      >
        {children}
      </div>
    );
  };

  const query = q.trim();
  let status: string | null = null;
  if (query && failed) status = "Search could not load.";
  else if (query && !eng) status = "Loading…";
  else if (query && !hits.length) status = `No results for “${query}”`;

  return (
    <>
      <Trigger
        href={props.pageHref}
        mac={mac}
        onOpen={show}
        onPrefetch={() => void loadEngine(props.version).catch(() => {})}
      />
      {/* biome-ignore lint/a11y/useKeyWithClickEvents: Esc closes natively */}
      <dialog
        ref={ref}
        aria-label="Search docs"
        onClick={(e) => {
          if (e.target === e.currentTarget) hide();
        }}
        className="search-dialog mx-auto mt-[min(12vh,96px)] mb-0 max-h-[min(560px,80dvh)] w-[640px] max-w-[calc(100vw-32px)] flex-col overflow-hidden rounded-[12px] border border-popover-border bg-popover p-0 text-foreground backdrop:bg-black/30 open:flex dark:backdrop:bg-black/50"
      >
        <div className="flex h-12 shrink-0 items-center gap-2.5 border-gray-400 border-b px-4">
          <Search size={16} aria-hidden className="shrink-0 text-muted-foreground" />
          <input
            ref={input}
            type="search"
            role="combobox"
            aria-expanded={items.length > 0}
            aria-controls={listId}
            aria-activedescendant={items.length ? optionId(active) : undefined}
            aria-autocomplete="list"
            aria-label="Search docs"
            placeholder="Search docs"
            autoComplete="off"
            spellCheck={false}
            value={q}
            onChange={(e) => {
              setQ(e.target.value);
              setActive(0);
            }}
            onKeyDown={onKeyDown}
            className="h-full min-w-0 flex-1 bg-transparent text-[15px] text-foreground outline-none placeholder:text-muted-foreground [&::-webkit-search-cancel-button]:hidden"
          />
          {q && (
            <button
              type="button"
              aria-label="Clear"
              onClick={() => {
                setQ("");
                input.current?.focus();
              }}
              className={`inline-flex size-6 items-center justify-center rounded-sm text-muted-foreground hover:text-foreground ${focusRing}`}
            >
              <X size={14} />
            </button>
          )}
          <kbd className="hidden h-5 items-center rounded-sm border border-gray-400 px-1.5 font-sans text-[11px] text-muted-foreground sm:inline-flex">
            Esc
          </kbd>
        </div>
        <div className="flex shrink-0 gap-2 border-gray-400 border-b px-3 py-2">
          <select
            aria-label="Section"
            value={tab}
            onChange={(e) => {
              setTab(e.target.value);
              setActive(0);
            }}
            className={selectCls}
          >
            <option value="">All sections</option>
            {props.tabs.map((t) => (
              <option key={t.path} value={t.path}>
                {t.title}
              </option>
            ))}
          </select>
          <select
            aria-label="Type"
            value={kind}
            onChange={(e) => {
              setKind(e.target.value as SearchKind | "");
              setActive(0);
            }}
            className={selectCls}
          >
            <option value="">All types</option>
            {SEARCH_KINDS.map((k) => (
              <option key={k} value={k}>
                {KIND_LABEL[k]}
              </option>
            ))}
          </select>
        </div>
        {status && (
          <p role="status" className="px-4 py-6 text-center text-body text-muted-foreground">
            {status}
          </p>
        )}
        <div
          id={listId}
          role="listbox"
          aria-label="Results"
          className="search-hits min-h-0 flex-1 overflow-y-auto overscroll-contain p-2 empty:hidden"
        >
          {!query &&
            recent.length > 0 && [
              <GroupLabel
                key="g-recent"
                label="Recent"
                extra={
                  <button
                    type="button"
                    onClick={() => {
                      writeRecent([]);
                      setRecent([]);
                      input.current?.focus();
                    }}
                    className={`rounded-sm text-meta text-muted-foreground hover:text-foreground ${focusRing}`}
                  >
                    Clear
                  </button>
                }
              />,
              ...recent.map((r) =>
                row(
                  { type: "recent", q: r },
                  `recent-${r}`,
                  <>
                    <History size={14} aria-hidden className="shrink-0 text-muted-foreground" />
                    <span className="truncate text-body">{r}</span>
                  </>,
                ),
              ),
            ]}
          {groups.flatMap(([k, hs]) => [
            <GroupLabel key={`g-${k}`} label={KIND_LABEL[k]} />,
            ...hs.map((hit) =>
              row(
                { type: "hit", hit },
                `${hit.path}#${hit.anchor}`,
                <HitText hit={hit} tabTitle={tabTitle(hit.tab)} />,
              ),
            ),
          ])}
          {askOn &&
            items
              .filter((it): it is Extract<Item, { type: "ask" }> => it.type === "ask")
              .flatMap((a, n) => [
                ...(n === 0 ? [<GroupLabel key="g-ask" label="Ask AI" />] : []),
                row(
                  a,
                  `ask-${a.name}`,
                  <>
                    <MessageSquare
                      size={14}
                      aria-hidden
                      className="shrink-0 text-muted-foreground"
                    />
                    <span className="min-w-0 flex-1 truncate text-body">
                      Ask {a.name} <span className="text-muted-foreground">“{query}”</span>
                    </span>
                  </>,
                ),
              ])}
        </div>
      </dialog>
    </>
  );
}

function GroupLabel({ label, extra }: { label: string; extra?: ReactNode }) {
  return (
    <div
      role="presentation"
      className="flex items-center justify-between px-2.5 pt-3 pb-1 first:pt-1"
    >
      <span className="font-medium text-meta text-muted-foreground">{label}</span>
      {extra}
    </div>
  );
}

function Trigger(props: {
  href: string | null;
  mac: boolean | null;
  onOpen: () => void;
  onPrefetch: () => void;
}) {
  const common = {
    "data-feature": "search",
    onPointerEnter: props.onPrefetch,
    onFocus: props.onPrefetch,
    onClick: (e: { preventDefault: () => void }) => {
      e.preventDefault();
      props.onOpen();
    },
  };
  const body = (
    <>
      <Search size={16} aria-hidden className="shrink-0" />
      <span className="hidden flex-1 text-left lg:inline">Search</span>
      {props.mac !== null && (
        <kbd className="hidden h-5 items-center rounded-sm border border-gray-400 px-1.5 font-sans text-[11px] lg:inline-flex">
          {props.mac ? "⌘K" : "Ctrl K"}
        </kbd>
      )}
    </>
  );
  // the static target has no search page: without JavaScript there is nothing to open
  const nojs = props.href ? "" : "[html:not(.js)_&]:hidden ";
  const cls = `${nojs}inline-flex h-8 shrink-0 items-center gap-2 rounded-lg text-body text-muted-foreground transition-colors hover:text-foreground max-lg:w-8 max-lg:justify-center max-lg:hover:bg-gray-300 lg:w-[220px] lg:border lg:border-gray-400 lg:pr-1.5 lg:pl-2.5 lg:hover:bg-gray-200 ${focusRing}`;
  // without JavaScript the link opens the server's search page; with it, the dialog
  return props.href ? (
    <a
      href={props.href}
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
  );
}
