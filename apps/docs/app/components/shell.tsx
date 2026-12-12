import { ChevronRight, ExternalLink, Menu, Moon, Sun, X } from "lucide-react";
import { type ReactNode, useEffect, useRef, useState } from "react";
import { Link, useNavigate, useRouteLoaderData } from "react-router";
import type { NavItem, Tab, TocItem } from "../content/types.ts";
import type { loader as rootLoader } from "../root.tsx";
import { SearchTrigger } from "./search-trigger.tsx";

interface PageRef {
  path: string;
  title: string;
}

const to = (path: string) => `/${path}`;
const holds = (i: NavItem, path: string): boolean =>
  i.path === path || (i.children ?? []).some((c) => holds(c, path));

const focusRing =
  "outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background";

function toggleTheme() {
  const dark = !document.documentElement.classList.contains("dark");
  document.documentElement.classList.toggle("dark", dark);
  try {
    localStorage.setItem("ket-docs:theme", dark ? "dark" : "light");
  } catch {
    // storage blocked: the choice lasts for this page only
  }
}

function IconButton(props: {
  label: string;
  onClick?: () => void;
  href?: string;
  children: ReactNode;
}) {
  const cls = `inline-flex size-8 shrink-0 items-center justify-center rounded-lg text-muted-foreground transition-colors hover:bg-gray-300 hover:text-foreground ${focusRing}`;
  return props.href ? (
    <a
      href={props.href}
      aria-label={props.label}
      title={props.label}
      className={cls}
      rel="noopener"
    >
      {props.children}
    </a>
  ) : (
    <button
      type="button"
      aria-label={props.label}
      title={props.label}
      className={cls}
      onClick={props.onClick}
    >
      {props.children}
    </button>
  );
}

function Tabs({
  tabs,
  active,
  className,
}: {
  tabs: Tab[];
  active: string | null;
  className: string;
}) {
  return (
    <nav aria-label="Sections" className={className}>
      {tabs.map((t) => (
        <Link
          key={t.path}
          to={to(t.path)}
          prefetch="intent"
          aria-current={t.path === active ? "page" : undefined}
          className={`relative flex h-full shrink-0 items-center font-medium text-body text-muted-foreground hover:text-foreground aria-[current=page]:text-foreground aria-[current=page]:after:absolute aria-[current=page]:after:inset-x-0 aria-[current=page]:after:bottom-0 aria-[current=page]:after:h-0.5 aria-[current=page]:after:bg-foreground ${focusRing}`}
        >
          {t.title}
        </Link>
      ))}
    </nav>
  );
}

function NavList({ items, current, depth }: { items: NavItem[]; current: string; depth: number }) {
  let section: string | undefined;
  return (
    <ul
      className={
        depth ? "ml-3 flex flex-col gap-px border-gray-400 border-l pl-2" : "flex flex-col gap-px"
      }
    >
      {items.map((item) => {
        const head = item.section !== section && item.section ? item.section : null;
        section = item.section;
        return (
          <li key={item.path} className="flex flex-col gap-px">
            {head && (
              <div className="mt-4 mb-1 px-2 font-medium text-meta text-muted-foreground first:mt-0">
                {head}
              </div>
            )}
            <NavRow item={item} current={current} depth={depth} />
          </li>
        );
      })}
    </ul>
  );
}

/** Long identifiers (`flags.cancel_scheduled_change`) may wrap only after `.` and `_`. */
export function softBreaks(title: string): ReactNode[] {
  const out: ReactNode[] = [];
  let at = 0;
  for (const part of title.split(/(?<=[._])/)) {
    if (at) out.push(<wbr key={at} />);
    out.push(part);
    at += part.length;
  }
  return out;
}

function NavRow({ item, current, depth }: { item: NavItem; current: string; depth: number }) {
  const onBranch = holds(item, current);
  const [open, setOpen] = useState(onBranch);
  useEffect(() => {
    if (onBranch) setOpen(true);
  }, [onBranch]);
  const active = item.path === current;
  const group = Boolean(item.children?.length || item.more);
  return (
    <>
      <div className="group relative flex items-center">
        <Link
          to={to(item.path)}
          prefetch="intent"
          aria-current={active ? "page" : undefined}
          className={`flex min-h-7 w-full items-center rounded-lg py-1 pl-2 text-body [overflow-wrap:break-word] ${group ? "pr-8" : "pr-2"} ${active ? "bg-sidebar-accent font-medium text-foreground" : "text-muted-foreground hover:text-foreground"} ${focusRing}`}
        >
          {softBreaks(item.title)}
        </Link>
        {item.children?.length ? (
          <button
            type="button"
            aria-label={open ? `Collapse ${item.title}` : `Expand ${item.title}`}
            aria-expanded={open}
            onClick={() => setOpen(!open)}
            className={`absolute right-1 inline-flex size-6 items-center justify-center rounded-sm text-muted-foreground hover:text-foreground ${focusRing}`}
          >
            <ChevronRight
              size={14}
              className={`transition-transform duration-[120ms] ${open ? "rotate-90" : ""}`}
            />
          </button>
        ) : item.more ? (
          <ChevronRight
            size={14}
            aria-hidden
            className="pointer-events-none absolute right-2 text-muted-foreground"
          />
        ) : null}
      </div>
      {item.children?.length && open ? (
        <NavList items={item.children} current={current} depth={depth + 1} />
      ) : null}
    </>
  );
}

function Toc({ toc }: { toc: TocItem[] }) {
  const [active, setActive] = useState<string | null>(null);
  useEffect(() => {
    const heads = toc
      .map((t) => document.getElementById(t.id))
      .filter((h): h is HTMLElement => Boolean(h));
    if (!heads.length || typeof IntersectionObserver === "undefined") return;
    const seen = new Map<string, boolean>();
    const io = new IntersectionObserver(
      (entries) => {
        for (const e of entries) seen.set(e.target.id, e.isIntersecting);
        const first = heads.find((h) => seen.get(h.id));
        if (first) setActive(first.id);
      },
      { rootMargin: "-64px 0px -60% 0px" },
    );
    for (const h of heads) io.observe(h);
    return () => io.disconnect();
  }, [toc]);
  return (
    <nav aria-label="On this page" className="flex flex-col gap-2">
      <div className="font-medium text-meta text-muted-foreground">On this page</div>
      <ul className="flex flex-col gap-1.5 border-gray-400 border-l">
        {toc.map((t) => (
          <li key={t.id}>
            <a
              href={`#${t.id}`}
              aria-current={t.id === active ? "location" : undefined}
              className={`-ml-px block border-l py-0.5 text-meta leading-5 ${t.depth === 3 ? "pl-6" : "pl-3"} ${t.id === active ? "border-foreground text-foreground" : "border-transparent text-muted-foreground hover:text-foreground"} ${focusRing}`}
            >
              {t.title}
            </a>
          </li>
        ))}
      </ul>
    </nav>
  );
}

function PrevNext({ prev, next }: { prev: PageRef | null; next: PageRef | null }) {
  if (!prev && !next) return null;
  const card = `flex min-w-0 flex-1 flex-col gap-0.5 rounded-xl border border-gray-400 px-4 py-3 hover:bg-gray-200 ${focusRing}`;
  return (
    <nav aria-label="Pages" className="mt-16 flex flex-col gap-3 sm:flex-row">
      {prev ? (
        <Link to={to(prev.path)} prefetch="intent" rel="prev" className={card}>
          <span className="text-meta text-muted-foreground">Previous</span>
          <span className="truncate font-medium text-body">{prev.title}</span>
        </Link>
      ) : (
        <span className="hidden flex-1 sm:block" />
      )}
      {next ? (
        <Link
          to={to(next.path)}
          prefetch="intent"
          rel="next"
          className={`${card} sm:items-end sm:text-right`}
        >
          <span className="text-meta text-muted-foreground">Next</span>
          <span className="max-w-full truncate font-medium text-body">{next.title}</span>
        </Link>
      ) : (
        <span className="hidden flex-1 sm:block" />
      )}
    </nav>
  );
}

function MobileNav(props: { tabs: Tab[]; tab: string | null; nav: NavItem[]; current: string }) {
  const ref = useRef<HTMLDialogElement>(null);
  return (
    <>
      <span className="lg:hidden">
        <IconButton label="Menu" onClick={() => ref.current?.showModal()}>
          <Menu size={16} />
        </IconButton>
      </span>
      {/* Esc closes natively; a click on the backdrop (the dialog box itself) or on a link closes too */}
      {/* biome-ignore lint/a11y/useKeyWithClickEvents: keyboard users close with Esc or the Close button */}
      <dialog
        ref={ref}
        aria-label="Navigation"
        className="sheet m-0 h-dvh max-h-dvh w-[300px] max-w-[85vw] border-popover-border border-r bg-popover p-0 text-foreground backdrop:bg-black/30"
        onClick={(e) => {
          if (e.target === e.currentTarget || (e.target as Element).closest("a"))
            e.currentTarget.close();
        }}
      >
        <div className="flex h-12 items-center justify-between border-gray-400 border-b px-4">
          <span className="font-semibold text-body">Ket docs</span>
          <IconButton label="Close" onClick={() => ref.current?.close()}>
            <X size={16} />
          </IconButton>
        </div>
        <div className="flex flex-col gap-6 overflow-y-auto p-3">
          <ul className="flex flex-col gap-px">
            {props.tabs.map((t) => (
              <li key={t.path}>
                <Link
                  to={to(t.path)}
                  aria-current={t.path === props.tab ? "page" : undefined}
                  className={`flex min-h-8 items-center rounded-lg px-2 font-medium text-body text-muted-foreground aria-[current=page]:text-foreground ${focusRing}`}
                >
                  {t.title}
                </Link>
              </li>
            ))}
          </ul>
          {props.nav.length > 0 && <NavList items={props.nav} current={props.current} depth={0} />}
        </div>
      </dialog>
    </>
  );
}

export function Shell(props: {
  tab: string | null;
  nav: NavItem[];
  current: string;
  toc: TocItem[];
  prev: PageRef | null;
  next: PageRef | null;
  /** a reference page with a try-it column: 1 120 px of content, no TOC (30 §7) */
  wide?: boolean;
  children: ReactNode;
}) {
  const root = useRouteLoaderData<typeof rootLoader>("root");
  const tabs = root?.tabs ?? [];
  const navigate = useNavigate();
  const { prev, next } = props;

  // `[` and `]` previous and next page, `t` theme (30 §15)
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.metaKey || e.ctrlKey || e.altKey || e.defaultPrevented) return;
      const t = e.target as HTMLElement | null;
      if (t?.closest("input, textarea, select, [contenteditable=true], dialog[open]")) return;
      if (e.key === "[" && prev) navigate(to(prev.path));
      else if (e.key === "]" && next) navigate(to(next.path));
      else if (e.key === "t") toggleTheme();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [navigate, prev, next]);

  const hasNav = props.nav.length > 0;
  return (
    <div className="min-h-dvh">
      <a
        href="#content"
        className="sr-only focus:not-sr-only focus:fixed focus:top-2 focus:left-2 focus:z-50 focus:rounded-lg focus:bg-popover focus:px-3 focus:py-1.5 focus:text-body"
      >
        Skip to content
      </a>
      <header className="sticky top-0 z-30 border-gray-400 border-b bg-background">
        <div className="mx-auto flex h-12 max-w-[1440px] items-center gap-2 px-4 lg:gap-8 lg:px-6">
          <MobileNav tabs={tabs} tab={props.tab} nav={props.nav} current={props.current} />
          <Link
            to="/"
            className={`shrink-0 rounded-sm font-semibold text-body tracking-[-0.1px] ${focusRing}`}
          >
            Ket docs
          </Link>
          <Tabs
            tabs={tabs}
            active={props.tab}
            className="hidden h-12 items-stretch gap-5 lg:flex"
          />
          <div className="ml-auto flex items-center gap-1">
            {root && (
              <span className="lg:mr-2">
                <SearchTrigger
                  version={root.version}
                  tabs={tabs}
                  pageHref={root.searchPage ? `${import.meta.env.BASE_URL}search` : null}
                />
              </span>
            )}
            {/* version select slot (30 §11): filled when the build has more than one version */}
            {root?.repoUrl && (
              <IconButton label="Repository" href={root.repoUrl}>
                <ExternalLink size={16} />
              </IconButton>
            )}
            <IconButton label="Toggle theme (T)" onClick={toggleTheme}>
              <Moon size={16} className="dark:hidden" />
              <Sun size={16} className="hidden dark:block" />
            </IconButton>
          </div>
        </div>
        <Tabs
          tabs={tabs}
          active={props.tab}
          className="flex h-10 items-stretch gap-5 overflow-x-auto border-gray-400 border-t px-4 lg:hidden"
        />
      </header>
      <div className="mx-auto flex max-w-[1440px]">
        {hasNav && (
          <aside
            aria-label="Pages"
            className="sticky top-12 hidden h-[calc(100dvh-48px)] w-[260px] shrink-0 overflow-y-auto overscroll-contain py-6 pr-3 pl-4 lg:block"
          >
            <NavList items={props.nav} current={props.current} depth={0} />
          </aside>
        )}
        <main id="content" className="min-w-0 flex-1 px-4 pt-8 pb-12 sm:px-8 lg:px-12">
          <div
            className={`mx-auto flex justify-center gap-12 ${props.wide ? "max-w-[1120px]" : "max-w-[1000px]"}`}
          >
            <div className={`min-w-0 flex-1 ${props.wide ? "" : "max-w-[720px]"}`}>
              {props.children}
              <PrevNext prev={prev} next={next} />
              {root?.contributing && props.current !== root.contributing && (
                <footer className="mt-12 border-gray-400 border-t pt-4 text-meta text-muted-foreground">
                  <Link
                    to={to(root.contributing)}
                    className={`rounded-sm hover:text-foreground ${focusRing}`}
                  >
                    Contributing
                  </Link>
                </footer>
              )}
            </div>
            {props.wide ? null : props.toc.length > 1 ? (
              <aside className="sticky top-20 hidden max-h-[calc(100dvh-112px)] w-[200px] shrink-0 self-start overflow-y-auto xl:block">
                <Toc toc={props.toc} />
              </aside>
            ) : (
              // keeps the column, so every page's text starts at the same left edge
              <div className="hidden w-[200px] shrink-0 xl:block" />
            )}
          </div>
        </main>
      </div>
    </div>
  );
}
