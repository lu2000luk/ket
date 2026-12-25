// The dashboard chrome (08 §2.5, §2.11, DESIGN.md "Shell" and "Sidebar"): the sidebar (`sidebar.tsx`: switcher, env
// pill, search, pinned pages, collapsible sections, help and member; 224 px, a 56 px rail with `[`, a drawer below
// `md`) sits on the app frame; the content is an inset panel (8 px from the window and the sidebar, radius 12, a
// hairline border, one tone brighter) holding a 48 px top bar with the breadcrumb (Org / Project / Env / Page, or the
// page's own crumbs), page actions and the pin button. Also the command palette, shortcut sheet, scratchpad and Op
// runner.
import { Link, useLocation, useNavigate } from "@tanstack/react-router";
import { Menu as MenuIcon, Pin, PinOff, Search } from "lucide-react";
import {
  type CSSProperties,
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { createPortal } from "react-dom";
import { AgentDock, AgentProvider, AgentTopBar, useAgent } from "@/components/agent/panel";
import type { IconSpec } from "@/components/icons/entity-icon";
import { Breadcrumb, type Crumb, PageCrumbs, PageIcon } from "@/components/page";
import { Scratchpad } from "@/components/scratchpad/scratchpad";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Sheet, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { ChromeTips } from "@/components/ui/tooltip";
import { shortcutText } from "@/lib/actions";
import { holdHeights } from "@/lib/held-heights";
import { t } from "@/lib/i18n";
import { findNav, NAV_ITEMS } from "@/lib/nav";
import { contextFromPath } from "@/lib/scratchpad";
import { can, type Me, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { usePins } from "@/lib/sidebar";
import { cn } from "@/lib/utils";
import { CommandPalette } from "./command-palette";
import { useHotkeys } from "./hotkeys";
import { OpRunner } from "./op-runner";
import { ShortcutSheet } from "./shortcut-sheet";
import { clampSidebarWidth, EnvNav, type QuickCreate, SidebarBody, SidebarEdge } from "./sidebar";

export { NavGroup, NavLink } from "./sidebar";

export interface Scope {
  me: Me;
  org?: MeOrg;
  project?: MeProject;
  env?: MeEnv;
}

export const envBase = (s: Scope) =>
  s.org && s.project && s.env ? `/${s.org.slug}/${s.project.slug}/${s.env.slug}` : null;

// --- sidebar state ----------------------------------------------------------------------------------------------

const RAIL_KEY = "ket:panel:sidebar";
const WIDTH_KEY = "ket:panel:sidebar:w";

function initialWidth(): number {
  try {
    const v = Number(localStorage.getItem(WIDTH_KEY));
    if (v > 0) return clampSidebarWidth(v);
  } catch {
    // storage blocked: the default width
  }
  return 224;
}

function initialRail(): boolean {
  try {
    const v = localStorage.getItem(RAIL_KEY);
    if (v === "rail" || v === "open") return v === "rail";
  } catch {
    // storage blocked: fall through to the width default
  }
  // no choice yet: a rail below 1024 px so the content keeps its width at 768
  return typeof matchMedia === "function" && matchMedia("(max-width: 1023px)").matches;
}

/** Where a page's top-bar actions render (see <TopBarActions>). */
const ActionsSlot = createContext<HTMLElement | null>(null);

/** Puts a page's actions on the right of the top bar (DESIGN.md "Shell": page actions on the right). */
export function TopBarActions({ children }: { children: ReactNode }) {
  const slot = useContext(ActionsSlot);
  // the top bar is chrome: its tooltips open after 200 ms
  return slot ? createPortal(<ChromeTips>{children}</ChromeTips>, slot) : null;
}

/** The page label of the breadcrumb: the longest nav item that prefixes the path below the env. */
export function pageLabel(pathname: string, base: string | null): string | null {
  if (!base || !pathname.startsWith(base)) return null;
  const rest = pathname.slice(base.length) || "/";
  if (rest === "/") return t("nav.overview");
  const hit = findNav(rest);
  return hit ? t(hit.item.label) : null;
}

export function AppShell({
  scope,
  sidebar,
  children,
}: {
  scope: Scope;
  sidebar?: ReactNode;
  children: ReactNode;
}) {
  const navigate = useNavigate();
  const [palette, setPalette] = useState(false);
  const [sheet, setSheet] = useState(false);
  const [runner, setRunner] = useState<{ open: boolean; name?: string }>({ open: false });
  const [scratch, setScratch] = useState(false);
  const [rail, setRailState] = useState(initialRail);
  const [width, setWidthState] = useState(initialWidth);
  const [drawer, setDrawer] = useState(false);
  const [slot, setSlot] = useState<HTMLElement | null>(null);
  const [pageCrumbs, setPageCrumbs] = useState<Crumb[] | null>(null);
  const [published, setPageIcon] = useState<{ path: string; icon: IconSpec | null } | null>(null);
  const base = envBase(scope);
  const pathname = useLocation({ select: (l) => l.pathname });
  const pins = usePins(scope.me.member.id, scope.project?.id);
  // the page below the env, pinnable from the top bar (the overview is always on top of the sidebar)
  const rest = base && pathname.startsWith(`${base}/`) ? pathname.slice(base.length) : null;
  // a pinned entity page keeps its pin's icon current (owner item 3n)
  const pinUpdate = pins.update;
  const own = published?.path === pathname;
  const pageIcon = own ? (published?.icon ?? null) : null;
  useEffect(() => {
    if (rest && own) pinUpdate(rest, { icon: pageIcon });
  }, [rest, own, pageIcon, pinUpdate]);
  const main = useRef<HTMLElement>(null);
  // skeletons take the height their content had last time, so an answer moves nothing
  useLayoutEffect(() => (main.current ? holdHeights(main.current) : undefined), []);
  // "Save as script" (or any link) navigates away: overlays close with the page they belonged to
  // biome-ignore lint/correctness/useExhaustiveDependencies: runs per navigation
  useEffect(() => {
    setScratch(false);
    setDrawer(false);
  }, [pathname]);

  const setRail = (v: boolean) => {
    setRailState(v);
    try {
      localStorage.setItem(RAIL_KEY, v ? "rail" : "open");
    } catch {
      // storage blocked: the choice lasts for this page only
    }
  };

  const setWidth = (w: number) => {
    setWidthState(w);
    try {
      localStorage.setItem(WIDTH_KEY, String(w));
    } catch {
      // storage blocked: the width lasts for this page only
    }
  };

  /** Runs an action of the registry (lib/actions.ts) from a key, the palette or a menu; false when it cannot. */
  const run = (id: string): boolean => {
    if (id === "palette") setPalette((o) => !o);
    else if (id === "shortcuts") setSheet(true);
    else if (id === "sidebar") setRail(!rail);
    else if (id.startsWith("go:")) {
      if (!base) return false;
      const path = id.slice(3);
      const item = NAV_ITEMS.find((i) => i.to === path);
      if (path !== "/" && !(item && can(scope.project, item.perm))) return false;
      void navigate({ href: path === "/" ? base : base + path });
    } else return false;
    return true;
  };
  // one stable function, so the palette's memoized groups do not rebuild on every shell render
  const runRef = useRef(run);
  runRef.current = run;
  const stableRun = useCallback((id: string) => runRef.current(id), []);
  useHotkeys(stableRun);

  const nav =
    sidebar ?? (scope.project && base ? <EnvNav base={base} project={scope.project} /> : null);
  const create: QuickCreate | undefined =
    scope.project && base
      ? {
          insight: can(scope.project, "insights:write") ? `${base}/insights/new` : undefined,
          sql: can(scope.project, "sql:read") ? `${base}/sql` : undefined,
          onScratchpad: pathname === `${base}/scratchpad` ? undefined : () => setScratch(true),
          onRunOp: () => setRunner({ open: true }),
        }
      : undefined;
  const sidebarProps = {
    scope,
    nav,
    pins: scope.project ? pins : undefined,
    create,
    onSearch: () => setPalette(true),
    onShortcuts: () => setSheet(true),
  };
  const crumbs: Crumb[] = [
    ...(scope.org ? [{ label: scope.org.name, href: `/${scope.org.slug}` }] : []),
    ...(scope.org && scope.project
      ? [{ label: scope.project.name, href: `/${scope.org.slug}/${scope.project.slug}` }]
      : []),
    ...(scope.env && base ? [{ label: scope.env.name, href: base }] : []),
  ];
  const page = pageLabel(pathname, base);
  // a page's own crumbs (PageHeader `breadcrumb`) replace the area label, so the path shows once
  if (pageCrumbs?.length) crumbs.push(...pageCrumbs);
  else if (page && pathname !== base) crumbs.push({ label: page });

  return (
    <AgentProvider scope={scope}>
      {/* the agent's wide view (an aside with data-agent-wide) takes the content panel's place; relative + clip: no
          box inside the shell reaches past the viewport and makes the document scroll */}
      <div
        data-slot="app-shell"
        className="relative flex h-dvh min-w-0 overflow-clip bg-frame [&:has(>[data-agent-wide])>[data-slot=content]]:hidden"
        data-env-kind={scope.env?.kind}
      >
        <SkipLink />
        <aside
          data-rail={rail || undefined}
          data-slot="sidebar"
          style={rail ? undefined : ({ "--sidebar-w": `${width}px` } as CSSProperties)}
          className={cn(
            "relative hidden shrink-0 flex-col bg-sidebar text-sidebar-foreground md:flex",
            rail ? "w-(--sidebar-rail)" : "w-(--sidebar-w)",
          )}
        >
          <SidebarBody {...sidebarProps} rail={rail} onRail={setRail} />
          <SidebarEdge rail={rail} width={width} onWidth={setWidth} onRail={setRail} />
        </aside>
        <Sheet open={drawer} onOpenChange={setDrawer}>
          <SheetPopup
            side="left"
            showCloseButton={false}
            className="bg-sidebar text-sidebar-foreground md:hidden"
          >
            <SheetTitle className="sr-only">{t("shell.nav")}</SheetTitle>
            <SidebarBody
              {...sidebarProps}
              rail={false}
              onSearch={() => {
                setDrawer(false);
                setPalette(true);
              }}
            />
          </SheetPopup>
        </Sheet>
        {/* the content floats in the frame: inset 8, radius 12, a hairline border, no shadow */}
        <div
          data-slot="content"
          className="flex min-w-0 flex-1 flex-col overflow-hidden bg-background md:my-2 md:me-2 md:rounded-3xl md:border"
        >
          <ChromeTips>
            <header className="flex h-(--topbar-h) min-w-0 shrink-0 items-center gap-2 border-b bg-background px-3 lg:px-4">
              <Button
                size="icon-sm"
                variant="ghost"
                className="md:hidden"
                aria-label={t("shell.open_nav")}
                onClick={() => setDrawer(true)}
              >
                <MenuIcon aria-hidden />
              </Button>
              {crumbs.length > 0 ? (
                <Breadcrumb items={crumbs} className="hidden min-w-0 flex-1 sm:block" />
              ) : (
                <Link
                  to="/"
                  className="me-auto rounded-sm font-semibold outline-none focus-visible:ring-2 focus-visible:ring-ring"
                >
                  Ket
                </Link>
              )}
              <div className="flex-1 sm:hidden" />
              <div ref={setSlot} className="flex shrink-0 items-center gap-2" />
              <AgentTopBar scope={scope} />
              {rest && <PinPage pins={pins} path={rest} fallback={page} icon={pageIcon} />}
              {/* the sidebar carries search from md up; the drawer is closed by default below it */}
              <Button
                variant="ghost"
                size="icon-sm"
                className="shrink-0 text-muted-foreground md:hidden"
                aria-label={`${t("palette.open")} (${shortcutText("palette")})`}
                tooltip={t("palette.open")}
                shortcut="palette"
                onClick={() => setPalette(true)}
              >
                <Search aria-hidden />
              </Button>
            </header>
          </ChromeTips>
          <main
            ref={main}
            id="main"
            tabIndex={-1}
            // relative: the containing block of absolute boxes in pages (sr-only text), so they scroll with <main>
            // instead of stretching the document below the shell
            className="relative min-h-0 min-w-0 flex-1 overflow-auto outline-none"
          >
            <PageCrumbs.Provider value={setPageCrumbs}>
              <PageIcon.Provider value={setPageIcon}>
                <ActionsSlot.Provider value={slot}>{children}</ActionsSlot.Provider>
              </PageIcon.Provider>
            </PageCrumbs.Provider>
          </main>
        </div>
        <AgentDock scope={scope} />
        <CommandPalette
          open={palette}
          onOpenChange={setPalette}
          scope={scope}
          onRunOp={(name) => setRunner({ open: true, name })}
          run={stableRun}
          // not on the scratchpad page: a second instance would share (and on close dispose) its editor model
          onScratchpad={pathname === `${base}/scratchpad` ? undefined : () => setScratch(true)}
        />
        {scope.org && scope.project && scope.env && (
          <Dialog open={scratch} onOpenChange={setScratch}>
            {/* opened from the palette (keyboard): no enter/exit motion, like the palette itself */}
            <DialogPopup
              className="max-h-[92vh] max-w-[min(96vw,110rem)] transition-none"
              bottomStickOnMobile={false}
            >
              <DialogHeader>
                <DialogTitle>{t("scratch.title")}</DialogTitle>
              </DialogHeader>
              <div className="min-h-0 overflow-auto px-6 pb-6">
                {scratch && (
                  <Scratchpad
                    org={scope.org}
                    project={scope.project}
                    env={scope.env}
                    initialContext={contextFromPath(pathname, base)}
                    className="lg:h-[70vh]"
                  />
                )}
              </div>
            </DialogPopup>
          </Dialog>
        )}
        <ShortcutSheet open={sheet} onOpenChange={setSheet} />
        <OpRunner
          open={runner.open}
          initialOp={runner.name}
          onOpenChange={(open) => setRunner((r) => ({ ...r, open }))}
          scope={scope}
        />
      </div>
    </AgentProvider>
  );
}

/** Pins the current page to the sidebar (label: the page's h1, else the area name) or unpins it. */
function PinPage({
  pins,
  path,
  fallback,
  icon,
}: {
  pins: ReturnType<typeof usePins>;
  path: string;
  fallback: string | null;
  /** the page's entity icon, stored with the pin */
  icon: IconSpec | null;
}) {
  const pinned = pins.isPinned(path);
  const label = pinned ? t("shell.unpin_page") : t("shell.pin_page");
  return (
    <Button
      variant="ghost"
      size="icon-sm"
      className="shrink-0 text-muted-foreground"
      aria-label={label}
      aria-pressed={pinned}
      onClick={() => {
        const h1 = document
          .querySelector('#main :is(h1, [role="heading"][aria-level="1"])')
          ?.textContent?.trim();
        pins.toggle({
          path,
          label: (h1 || fallback || path).slice(0, 80),
          ...(icon ? { icon } : {}),
        });
      }}
    >
      {pinned ? <PinOff aria-hidden /> : <Pin aria-hidden />}
    </Button>
  );
}

/** "Skip to content": the agent's wide view while it hides the content panel */
function SkipLink() {
  const wide = useAgent()?.wide;
  return (
    <a
      href={wide ? "#agent-wide" : "#main"}
      className="sr-only focus:not-sr-only focus:absolute focus:top-2 focus:left-2 focus:z-50 focus:rounded-md focus:bg-background focus:px-3 focus:py-2"
    >
      {t("shell.skip")}
    </a>
  );
}
