// The dashboard chrome (08 §2.5, §2.11, DESIGN.md "Shell"): a sidebar with the org/project switcher and the env
// pill on top (224 px, collapsible to a 56 px rail with `[`; a drawer below `md`), a 48 px top bar with the
// breadcrumb (Org / Project / Env / Page), page actions and Cmd+K, the command palette, shortcut sheet and user menu.
import { useQuery } from "@tanstack/react-query";
import { Link, useLocation, useNavigate } from "@tanstack/react-router";
import {
  LayoutDashboard,
  Menu as MenuIcon,
  PanelLeftClose,
  PanelLeftOpen,
  Search,
} from "lucide-react";
import { createContext, type ReactNode, useContext, useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { Breadcrumb, type Crumb } from "@/components/page";
import { Scratchpad } from "@/components/scratchpad/scratchpad";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Kbd, KbdGroup } from "@/components/ui/kbd";
import { ScrollArea } from "@/components/ui/scroll-area";
import { Sheet, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { NAV, NAV_ITEMS, navPaths } from "@/lib/nav";
import { contextFromPath } from "@/lib/scratchpad";
import { can, instanceQuery, type Me, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { cn } from "@/lib/utils";
import { CommandPalette } from "./command-palette";
import { EnvSwitcher } from "./env-switcher";
import { isMac, useHotkeys } from "./hotkeys";
import { OpRunner } from "./op-runner";
import { ShortcutSheet } from "./shortcut-sheet";
import { UserMenu } from "./user-menu";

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

/** Whether nav items render as the icon rail (labels stay as accessible names). */
const RailContext = createContext(false);

/** Where a page's top-bar actions render (see <TopBarActions>). */
const ActionsSlot = createContext<HTMLElement | null>(null);

/** Puts a page's actions on the right of the top bar (DESIGN.md "Shell": page actions on the right). */
export function TopBarActions({ children }: { children: ReactNode }) {
  const slot = useContext(ActionsSlot);
  return slot ? createPortal(children, slot) : null;
}

/** The page label of the breadcrumb: the longest nav item that prefixes the path below the env. */
export function pageLabel(pathname: string, base: string | null): string | null {
  if (!base || !pathname.startsWith(base)) return null;
  const rest = pathname.slice(base.length) || "/";
  if (rest === "/") return t("nav.overview");
  const hits = NAV_ITEMS.flatMap((i) =>
    navPaths(i)
      .filter((to) => rest === to || rest.startsWith(`${to}/`))
      .map((to) => ({ to, label: i.label })),
  ).sort((a, b) => b.to.length - a.to.length);
  return hits[0] ? t(hits[0].label) : null;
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
  const [drawer, setDrawer] = useState(false);
  const [slot, setSlot] = useState<HTMLElement | null>(null);
  const base = envBase(scope);
  const pathname = useLocation({ select: (l) => l.pathname });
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

  useHotkeys({
    palette: () => setPalette((o) => !o),
    sheet: () => setSheet(true),
    sidebar: () => setRail(!rail),
    go: (key) => {
      if (!base) return false;
      const item = NAV_ITEMS.find((i) => i.key === key && can(scope.project, i.perm));
      const to = key === "h" ? base : item && base + item.to;
      if (to) void navigate({ href: to });
      return !!to;
    },
  });

  const nav =
    sidebar ?? (scope.project && base ? <EnvNav base={base} project={scope.project} /> : null);
  const crumbs: Crumb[] = [
    ...(scope.org ? [{ label: scope.org.name, href: `/${scope.org.slug}` }] : []),
    ...(scope.org && scope.project
      ? [{ label: scope.project.name, href: `/${scope.org.slug}/${scope.project.slug}` }]
      : []),
    ...(scope.env && base ? [{ label: scope.env.name, href: base }] : []),
  ];
  const page = pageLabel(pathname, base);
  if (page && pathname !== base) crumbs.push({ label: page });

  return (
    <div className="flex h-dvh min-w-0" data-env-kind={scope.env?.kind}>
      <a
        href="#main"
        className="sr-only focus:not-sr-only focus:absolute focus:top-2 focus:left-2 focus:z-50 focus:rounded-md focus:bg-background focus:px-3 focus:py-2"
      >
        {t("shell.skip")}
      </a>
      <aside
        data-rail={rail || undefined}
        className={cn(
          "hidden shrink-0 flex-col border-e bg-sidebar text-sidebar-foreground md:flex",
          rail ? "w-(--sidebar-rail)" : "w-(--sidebar-w)",
        )}
      >
        <RailContext.Provider value={rail}>
          <SidebarBody scope={scope} nav={nav} rail={rail} onRail={setRail} />
        </RailContext.Provider>
      </aside>
      <Sheet open={drawer} onOpenChange={setDrawer}>
        <SheetPopup
          side="left"
          showCloseButton={false}
          className="bg-sidebar text-sidebar-foreground md:hidden"
        >
          <SheetTitle className="sr-only">{t("shell.nav")}</SheetTitle>
          <SidebarBody scope={scope} nav={nav} rail={false} />
        </SheetPopup>
      </Sheet>
      <div className="flex min-w-0 flex-1 flex-col">
        <header className="flex h-(--topbar-h) min-w-0 shrink-0 items-center gap-2 border-b border-t-2 border-t-(--env-accent) bg-background px-3 lg:px-4">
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
          <Button
            variant="outline"
            size="sm"
            className="shrink-0 text-muted-foreground"
            onClick={() => setPalette(true)}
            aria-keyshortcuts="Meta+K Control+K"
          >
            <Search aria-hidden />
            <span className="hidden lg:inline">{t("palette.open")}</span>
            <KbdGroup className="hidden lg:inline-flex">
              <Kbd>{isMac() ? "⌘" : "Ctrl"}</Kbd>
              <Kbd>K</Kbd>
            </KbdGroup>
          </Button>
          <UserMenu me={scope.me} onShortcuts={() => setSheet(true)} />
        </header>
        <main id="main" tabIndex={-1} className="min-h-0 min-w-0 flex-1 overflow-auto outline-none">
          <ActionsSlot.Provider value={slot}>{children}</ActionsSlot.Provider>
        </main>
      </div>
      <CommandPalette
        open={palette}
        onOpenChange={setPalette}
        scope={scope}
        onRunOp={(name) => setRunner({ open: true, name })}
        onShortcuts={() => setSheet(true)}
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
  );
}

function SidebarBody({
  scope,
  nav,
  rail,
  onRail,
}: {
  scope: Scope;
  nav: ReactNode;
  rail: boolean;
  /** absent in the mobile drawer (it has no rail) */
  onRail?: (rail: boolean) => void;
}) {
  return (
    <div className="flex h-full min-h-0 flex-col">
      <div className={cn("flex flex-col gap-1 border-b p-2", rail && "items-stretch")}>
        {scope.org ? (
          <EnvSwitcher scope={scope} rail={rail} />
        ) : (
          <Link
            to="/"
            className="flex h-8 items-center rounded-md px-2 font-semibold text-foreground outline-none focus-visible:ring-2 focus-visible:ring-sidebar-ring"
          >
            {rail ? "K" : "Ket"}
          </Link>
        )}
      </div>
      <ScrollArea className="flex-1">
        <nav aria-label={t("shell.nav")} className="flex flex-col gap-4 p-2 pb-4">
          {nav}
        </nav>
      </ScrollArea>
      <ShellFooter rail={rail} onRail={onRail} />
    </div>
  );
}

function EnvNav({ base, project }: { base: string; project: MeProject }) {
  return (
    <>
      <NavLink href={base} icon={<LayoutDashboard aria-hidden />} exact>
        {t("nav.overview")}
      </NavLink>
      {NAV.map((g) => {
        const items = g.items.filter((i) => can(project, i.perm));
        if (items.length === 0) return null;
        return (
          <NavGroup key={g.label} label={t(g.label)}>
            {items.map((i) => (
              <NavLink
                key={i.to}
                href={base + i.to}
                also={i.also?.map((p) => base + p)}
                icon={<i.icon aria-hidden />}
              >
                {t(i.label)}
              </NavLink>
            ))}
          </NavGroup>
        );
      })}
    </>
  );
}

/** A titled group of sidebar links (the title hides in the rail, a hairline separates groups there). */
export function NavGroup({ label, children }: { label: string; children: ReactNode }) {
  const rail = useContext(RailContext);
  return (
    <div className={cn("flex flex-col gap-px", rail && "border-t pt-2 first:border-0 first:pt-0")}>
      <h2 className={cn("px-2 pb-1 text-micro text-muted-foreground", rail && "sr-only")}>
        {label}
      </h2>
      {children}
    </div>
  );
}

/** A sidebar link to a built href (pages that do not exist yet still resolve through the shell placeholder). */
export function NavLink({
  href,
  icon,
  exact,
  also,
  children,
}: {
  href: string;
  icon?: ReactNode;
  exact?: boolean;
  /** other hrefs under which this link shows as active */
  also?: string[];
  children: ReactNode;
}) {
  const rail = useContext(RailContext);
  const { pathname } = useLocation();
  const alsoActive = also?.some((h) => pathname === h || pathname.startsWith(`${h}/`));
  // the splat route matches every href below the env; the router picks a more specific route when one exists
  return (
    <Link
      to={href as "/"}
      activeOptions={{ exact: !!exact }}
      title={rail && typeof children === "string" ? children : undefined}
      className={cn(
        "flex h-7 min-w-0 items-center gap-2 rounded-md px-2 text-body outline-none hover:bg-sidebar-accent hover:text-sidebar-accent-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring [&_svg]:size-4 [&_svg]:shrink-0",
        "data-[status=active]:bg-sidebar-accent data-[status=active]:font-medium data-[status=active]:text-sidebar-accent-foreground",
        alsoActive && "bg-sidebar-accent font-medium text-sidebar-accent-foreground",
        rail && "justify-center px-0",
      )}
    >
      {icon}
      <span className={cn("min-w-0 truncate", rail && "sr-only")}>{children}</span>
    </Link>
  );
}

function ShellFooter({ rail, onRail }: { rail: boolean; onRail?: (rail: boolean) => void }) {
  const api = useApi();
  const instance = useQuery(instanceQuery(api));
  return (
    <div
      className={cn(
        "flex items-center gap-2 border-t px-2 py-2 text-meta text-muted-foreground",
        rail && "flex-col",
      )}
    >
      {!rail && (
        <span className="flex min-w-0 flex-1 items-center gap-2 px-2">
          <span className="tabular-nums">{instance.data ? `v${instance.data.version}` : null}</span>
          {instance.data?.source_url && (
            // AGPL §13 (08 §9.8): the source of the running build
            <a className="truncate underline" href={instance.data.source_url}>
              {t("shell.source")}
            </a>
          )}
        </span>
      )}
      {onRail && (
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={rail ? t("shell.expand_sidebar") : t("shell.collapse_sidebar")}
          title={`${rail ? t("shell.expand_sidebar") : t("shell.collapse_sidebar")} ([)`}
          aria-keyshortcuts="["
          onClick={() => onRail(!rail)}
        >
          {rail ? <PanelLeftOpen aria-hidden /> : <PanelLeftClose aria-hidden />}
        </Button>
      )}
    </div>
  );
}
