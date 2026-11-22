// The dashboard chrome (08 §2.5, §2.11): sidebar, top bar with the org/project/env switcher (env-colored, production
// red), command palette, shortcut sheet and user menu. Desktop only (OD-16): below 1280 px the page scrolls.
import { useQuery } from "@tanstack/react-query";
import { Link, useLocation, useNavigate } from "@tanstack/react-router";
import { LayoutDashboard, Search } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { Scratchpad } from "@/components/scratchpad/scratchpad";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Kbd, KbdGroup } from "@/components/ui/kbd";
import { ScrollArea } from "@/components/ui/scroll-area";
import { useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { NAV, NAV_ITEMS } from "@/lib/nav";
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
  const base = envBase(scope);
  const pathname = useLocation({ select: (l) => l.pathname });
  // "Save as script" (or any link) navigates away: the overlay closes with the page it belonged to
  // biome-ignore lint/correctness/useExhaustiveDependencies: runs per navigation
  useEffect(() => setScratch(false), [pathname]);

  useHotkeys({
    palette: () => setPalette((o) => !o),
    sheet: () => setSheet(true),
    go: (key) => {
      if (!base) return false;
      const item = NAV_ITEMS.find((i) => i.key === key && can(scope.project, i.perm));
      const to = key === "h" ? base : item && base + item.to;
      if (to) void navigate({ href: to });
      return !!to;
    },
  });

  return (
    <div className="flex h-screen min-w-[1280px]" data-env-kind={scope.env?.kind}>
      <a
        href="#main"
        className="sr-only focus:not-sr-only focus:absolute focus:top-2 focus:left-2 focus:z-50 focus:rounded-md focus:bg-background focus:px-3 focus:py-2"
      >
        {t("shell.skip")}
      </a>
      <aside className="flex w-60 shrink-0 flex-col border-e bg-sidebar text-sidebar-foreground">
        <div className="flex h-12 items-center px-4 font-semibold text-foreground">
          <Link
            to="/"
            className="rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring"
          >
            Ket
          </Link>
        </div>
        <ScrollArea className="flex-1">
          <nav aria-label={t("shell.nav")} className="flex flex-col gap-4 px-2 pb-4">
            {sidebar ??
              (scope.project && base ? <EnvNav base={base} project={scope.project} /> : null)}
          </nav>
        </ScrollArea>
        <ShellFooter />
      </aside>
      <div className="flex min-w-0 flex-1 flex-col">
        <header className="flex h-12 min-w-0 shrink-0 items-center gap-3 border-b border-t-2 border-t-(--env-accent) px-4">
          <EnvSwitcher scope={scope} />
          {scope.env && (
            <Badge
              variant={scope.env.kind === "production" ? "error" : "outline"}
              className="shrink-0"
            >
              {t(`env.${scope.env.kind}`)}
            </Badge>
          )}
          <div className="flex-1" />
          <Button
            variant="outline"
            size="sm"
            className="shrink-0"
            onClick={() => setPalette(true)}
            aria-keyshortcuts="Meta+K Control+K"
          >
            <Search aria-hidden />
            {t("palette.open")}
            <KbdGroup>
              <Kbd>{isMac() ? "⌘" : "Ctrl"}</Kbd>
              <Kbd>K</Kbd>
            </KbdGroup>
          </Button>
          <UserMenu me={scope.me} onShortcuts={() => setSheet(true)} />
        </header>
        <main id="main" tabIndex={-1} className="min-h-0 flex-1 overflow-auto outline-none">
          {children}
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
          <div key={g.label} className="flex flex-col gap-0.5">
            <h2 className="px-2 pb-1 font-medium text-muted-foreground text-xs">{t(g.label)}</h2>
            {items.map((i) => (
              <NavLink key={i.to} href={base + i.to} icon={<i.icon aria-hidden />}>
                {t(i.label)}
              </NavLink>
            ))}
          </div>
        );
      })}
    </>
  );
}

/** A sidebar link to a built href (pages that do not exist yet still resolve through the shell placeholder). */
export function NavLink({
  href,
  icon,
  exact,
  children,
}: {
  href: string;
  icon?: ReactNode;
  exact?: boolean;
  children: ReactNode;
}) {
  // the splat route matches every href below the env; the router picks a more specific route when one exists
  return (
    <Link
      to={href as "/"}
      activeOptions={{ exact: !!exact }}
      className={cn(
        "flex h-8 min-w-0 items-center gap-2 rounded-md px-2 text-sm outline-none hover:bg-sidebar-accent hover:text-sidebar-accent-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring [&_svg]:size-4 [&_svg]:shrink-0",
        "data-[status=active]:bg-sidebar-accent data-[status=active]:font-medium data-[status=active]:text-sidebar-accent-foreground",
      )}
    >
      {icon}
      <span className="min-w-0 truncate">{children}</span>
    </Link>
  );
}

function ShellFooter() {
  const api = useApi();
  const instance = useQuery(instanceQuery(api));
  return (
    <div className="flex items-center justify-between border-t px-4 py-2 text-muted-foreground text-xs">
      <span>{instance.data ? `v${instance.data.version}` : null}</span>
      {instance.data?.source_url && (
        // AGPL §13 (08 §9.8): the source of the running build
        <a className="underline" href={instance.data.source_url}>
          {t("shell.source")}
        </a>
      )}
    </div>
  );
}
