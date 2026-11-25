// The dashboard sidebar (08 §2.5, DESIGN.md "Sidebar"): org/project switcher, env pill, search and quick-create on
// top; Overview, pinned pages and the collapsible sections of `lib/nav.ts`; help and the member's row at the bottom.
// Collapses to a 56 px icon rail (sections become flyout menus, labels become tooltips) and is a drawer below `md`.
import { useQuery } from "@tanstack/react-query";
import { Link, useLocation } from "@tanstack/react-router";
import {
  BookOpen,
  ChevronRight,
  CircleHelp,
  Code2,
  Keyboard,
  LayoutDashboard,
  LucideProvider,
  Moon,
  PanelLeftClose,
  PanelLeftOpen,
  Pin,
  PinOff,
  Plus,
  Search,
  Sparkles,
  Sun,
} from "lucide-react";
import {
  createContext,
  type KeyboardEvent,
  type ReactElement,
  type ReactNode,
  useContext,
  useEffect,
  useId,
  useState,
} from "react";
import { Button } from "@/components/ui/button";
import { Kbd, KbdGroup } from "@/components/ui/kbd";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuLinkItem,
  MenuPopup,
  MenuSeparator,
  MenuShortcut,
  MenuTrigger,
} from "@/components/ui/menu";
import { ScrollArea } from "@/components/ui/scroll-area";
import { Tooltip, TooltipPopup, TooltipTrigger } from "@/components/ui/tooltip";
import { useApi } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { findNav, NAV, type NavItem, type NavSection } from "@/lib/nav";
import { can, instanceQuery, type Me, type MeProject } from "@/lib/session";
import { type Pin as PinEntry, type Pins, useSectionOpen } from "@/lib/sidebar";
import { setTheme } from "@/lib/theme";
import { cn } from "@/lib/utils";
import type { Scope } from "./app-shell";
import { EnvPill, ScopeSwitcher } from "./env-switcher";
import { isMac } from "./hotkeys";
import { UserMenu } from "./user-menu";

interface SidebarState {
  /** labels hide, items become icons with tooltips */
  rail: boolean;
  /** collapsed sections are stored per member */
  member: string;
  pins?: Pins;
}

const SidebarContext = createContext<SidebarState>({ rail: false, member: "" });

/** Quick-create entries of the "New" menu (only shown inside an environment). */
export interface QuickCreate {
  insight?: string;
  sql?: string;
  onScratchpad?: () => void;
  onRunOp: () => void;
}

export function SidebarBody({
  scope,
  nav,
  rail,
  pins,
  create,
  onRail,
  onSearch,
  onShortcuts,
}: {
  scope: Scope;
  nav: ReactNode;
  rail: boolean;
  pins?: Pins;
  create?: QuickCreate;
  /** absent in the mobile drawer (it has no rail) */
  onRail?: (rail: boolean) => void;
  onSearch: () => void;
  onShortcuts: () => void;
}) {
  return (
    <SidebarContext.Provider value={{ rail, member: scope.me.member.id, pins }}>
      {/* sidebar icons draw 1.75px next to the 13/500 labels (DESIGN.md "Sidebar"); menus reset to 1.5 */}
      <LucideProvider strokeWidth={1.75} nonScalingStroke>
        <div className="flex h-full min-h-0 flex-col">
          <div className={cn("flex flex-col gap-2 p-2", rail && "items-center")}>
            <ScopeSwitcher scope={scope} rail={rail} />
            {scope.project && (
              <div className={cn("flex min-w-0", !rail && "ps-[7px]")}>
                <EnvPill scope={scope} rail={rail} />
              </div>
            )}
            <div className={cn("flex items-center gap-1", rail && "flex-col")}>
              <SearchButton rail={rail} onClick={onSearch} />
              {create && !rail && <NewMenu create={create} />}
            </div>
          </div>
          <ScrollArea className="min-h-0 flex-1">
            <nav
              aria-label={t("shell.nav")}
              onKeyDown={onNavKeys}
              className={cn("flex flex-col gap-0.5 px-2 pt-2 pb-4", rail && "items-center gap-2")}
            >
              {nav}
            </nav>
          </ScrollArea>
          <SidebarFooter me={scope.me} rail={rail} onRail={onRail} onShortcuts={onShortcuts} />
        </div>
      </LucideProvider>
    </SidebarContext.Provider>
  );
}

/** Arrow keys move between the visible rows of the nav (links and section headers), Home/End jump. */
function onNavKeys(e: KeyboardEvent<HTMLElement>) {
  if (e.defaultPrevented || !["ArrowDown", "ArrowUp", "Home", "End"].includes(e.key)) return;
  const rows = Array.from(e.currentTarget.querySelectorAll<HTMLElement>("[data-nav-row]")).filter(
    (el) => !el.closest("[inert]"),
  );
  const i = rows.indexOf(document.activeElement as HTMLElement);
  if (i < 0) return;
  e.preventDefault();
  const last = rows.length - 1;
  const next =
    e.key === "Home"
      ? 0
      : e.key === "End"
        ? last
        : Math.min(last, Math.max(0, i + (e.key === "ArrowDown" ? 1 : -1)));
  rows[next]?.focus();
}

/** A label on hover/focus for rail controls (the label stays their accessible name). */
function RailTip({
  label,
  hint,
  children,
}: {
  label: string;
  hint?: string;
  children: ReactElement;
}) {
  return (
    <Tooltip>
      <TooltipTrigger render={children} />
      <TooltipPopup side="right" sideOffset={8}>
        <span className="flex items-center gap-2">
          {label}
          {hint && <span className="text-muted-foreground">{hint}</span>}
        </span>
      </TooltipPopup>
    </Tooltip>
  );
}

function SearchButton({ rail, onClick }: { rail: boolean; onClick: () => void }) {
  const mod = isMac() ? "⌘" : "Ctrl";
  if (rail)
    return (
      <RailTip label={t("palette.open")} hint={`${mod} K`}>
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={`${t("palette.open")} (${mod} K)`}
          aria-keyshortcuts="Meta+K Control+K"
          onClick={onClick}
        >
          <Search aria-hidden />
        </Button>
      </RailTip>
    );
  return (
    <button
      type="button"
      onClick={onClick}
      aria-keyshortcuts="Meta+K Control+K"
      className="flex h-7 min-w-0 flex-1 items-center gap-1.5 rounded-md border border-sidebar-border bg-background/60 ps-[6px] pe-1 text-muted-foreground outline-none hover:bg-background hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring"
    >
      <Search aria-hidden className="size-4 shrink-0" />
      <span className="flex-1 truncate text-start">{t("palette.open")}</span>
      <KbdGroup>
        <Kbd>{mod}</Kbd>
        <Kbd>K</Kbd>
      </KbdGroup>
    </button>
  );
}

function NewMenu({ create }: { create: QuickCreate }) {
  return (
    <Menu>
      <MenuTrigger
        render={<Button size="icon-sm" variant="ghost" aria-label={t("shell.new")} />}
        title={t("shell.new")}
      >
        <Plus aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end" className="w-52">
        {create.insight && (
          <MenuLinkItem render={<Link to={create.insight as "/"} />}>
            {t("shell.new_insight")}
          </MenuLinkItem>
        )}
        {create.sql && (
          <MenuLinkItem render={<Link to={create.sql as "/"} />}>{t("shell.new_sql")}</MenuLinkItem>
        )}
        {create.onScratchpad && (
          <MenuItem onClick={create.onScratchpad}>{t("shell.new_scratch")}</MenuItem>
        )}
        <MenuItem onClick={create.onRunOp}>{t("shell.new_op")}</MenuItem>
      </MenuPopup>
    </Menu>
  );
}

// --- env navigation (from the one config in lib/nav.ts) -----------------------------------------------------------

function visibleSections(project: MeProject): NavSection[] {
  return NAV.map((s) => ({
    ...s,
    items: s.items
      .filter((i) => can(project, i.perm))
      .map((i) => ({ ...i, children: i.children?.filter((c) => can(project, c.perm)) })),
  })).filter((s) => s.items.length > 0);
}

const flat = (items: NavItem[]) =>
  items.flatMap((i) => [
    { item: i, nested: false },
    ...(i.children ?? []).map((c) => ({ item: c, nested: true })),
  ]);

export function EnvNav({ base, project }: { base: string; project: MeProject }) {
  const { rail, pins } = useContext(SidebarContext);
  const pathname = useLocation({ select: (l) => l.pathname });
  const rest = pathname.startsWith(base) ? pathname.slice(base.length) || "/" : null;
  const hit = rest ? findNav(rest) : undefined;
  const sections = visibleSections(project);
  const pinned = pins?.pins ?? [];

  return (
    <>
      <div className={cn("flex flex-col gap-px pb-4", rail && "items-center gap-1 pb-0")}>
        <NavLink href={base} icon={<LayoutDashboard aria-hidden />} current={rest === "/"}>
          {t("nav.overview")}
        </NavLink>
      </div>
      {pinned.length > 0 && (
        <NavGroup id="pinned" label={t("shell.pinned")}>
          {pinned.map((p) => {
            const Icon = findNav(p.path)?.item.icon ?? Pin;
            return (
              <NavLink
                key={p.path}
                href={base + p.path}
                icon={<Icon aria-hidden />}
                current={rest === p.path}
                pin={p}
              >
                {p.label}
              </NavLink>
            );
          })}
        </NavGroup>
      )}
      {rail ? (
        <div className="flex flex-col items-center gap-1 border-sidebar-border border-t pt-2">
          {sections.map((s) => (
            <RailSection
              key={s.id}
              section={s}
              base={base}
              active={hit?.section.id === s.id}
              current={hit?.item.to}
            />
          ))}
        </div>
      ) : (
        sections.map((s) => (
          <NavGroup
            key={s.id}
            id={s.id}
            label={t(s.label)}
            defaultOpen={!!s.defaultOpen}
            active={hit?.section.id === s.id}
          >
            {flat(s.items).map(({ item, nested }) => (
              <NavLink
                key={item.to}
                href={base + item.to}
                icon={<item.icon aria-hidden />}
                nested={nested}
                current={hit?.item.to === item.to}
                shortcut={item.key}
                pin={{ path: item.to, label: t(item.label) }}
              >
                {t(item.label)}
              </NavLink>
            ))}
          </NavGroup>
        ))
      )}
    </>
  );
}

/** A section in the rail: its icon opens a flyout menu of the section's items. */
function RailSection({
  section,
  base,
  active,
  current,
}: {
  section: NavSection;
  base: string;
  active: boolean;
  current?: string;
}) {
  const label = t(section.label);
  return (
    <Menu>
      <RailTip label={label}>
        <MenuTrigger
          data-nav-row
          data-active={active || undefined}
          aria-label={label}
          className="flex size-8 items-center justify-center rounded-md text-sidebar-foreground outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring data-active:bg-sidebar-accent data-popup-open:bg-sidebar-accent/60 data-active:text-foreground"
        >
          <section.icon aria-hidden className="size-4" />
        </MenuTrigger>
      </RailTip>
      <MenuPopup side="right" align="start" sideOffset={8} className="w-56">
        <MenuGroup>
          <MenuGroupLabel>{label}</MenuGroupLabel>
          {flat(section.items).map(({ item, nested }) => (
            <MenuLinkItem
              key={item.to}
              render={<Link to={(base + item.to) as "/"} />}
              className={cn(nested && "ps-[29px]", current === item.to && "font-medium")}
              aria-current={current === item.to ? "page" : undefined}
            >
              {!nested && <item.icon aria-hidden />}
              {t(item.label)}
              {item.key && <MenuShortcut>G {item.key.toUpperCase()}</MenuShortcut>}
            </MenuLinkItem>
          ))}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

// --- building blocks (also used by the org and account sidebars) ---------------------------------------------------

/**
 * A titled, collapsible group of sidebar links. The open state is stored per member under `id` (default: the
 * label); `active` (the group holds the current page) opens it. In the rail the title hides and a hairline separates
 * groups. Mouse toggles animate (≤ 180 ms, grid rows + opacity); keyboard toggles and reduced motion do not.
 */
export function NavGroup({
  id,
  label,
  defaultOpen = true,
  active = false,
  children,
}: {
  id?: string;
  label: string;
  defaultOpen?: boolean;
  active?: boolean;
  children: ReactNode;
}) {
  const { rail, member } = useContext(SidebarContext);
  const [open, setOpen, reveal] = useSectionOpen(member, id ?? label, defaultOpen || active);
  const [instant, setInstant] = useState(true);
  const region = useId();
  // the current page moved into this group: show it (a stored "collapsed" gives way)
  // biome-ignore lint/correctness/useExhaustiveDependencies: only when `active` turns on
  useEffect(() => {
    if (active) reveal();
  }, [active]);

  if (rail)
    return (
      <div className="flex flex-col items-center gap-1 border-sidebar-border border-t pt-2 first:border-0 first:pt-0">
        <h2 className="sr-only">{label}</h2>
        {children}
      </div>
    );

  const toggle = (next: boolean, keyboard: boolean) => {
    setInstant(keyboard);
    setOpen(next);
  };
  return (
    <div className="flex flex-col">
      <h2 className="flex">
        <button
          type="button"
          data-nav-row
          aria-expanded={open}
          aria-controls={region}
          onClick={(e) => toggle(!open, e.detail === 0)}
          onKeyDown={(e) => {
            if ((e.key === "ArrowRight" && !open) || (e.key === "ArrowLeft" && open)) {
              e.preventDefault();
              toggle(!open, true);
            }
          }}
          className="group/sec flex h-7 min-w-0 flex-1 items-center gap-1.5 rounded-md ps-2 pe-2 font-medium text-meta text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring focus-visible:ring-inset"
        >
          <span className="truncate">{label}</span>
          <ChevronRight
            aria-hidden
            data-instant={instant || undefined}
            className={cn(
              "size-3 shrink-0 text-muted-foreground transition-transform duration-(--duration-fast) ease-out group-hover/sec:text-foreground data-instant:transition-none motion-reduce:transition-none",
              open && "rotate-90",
            )}
          />
        </button>
      </h2>
      <div
        id={region}
        aria-hidden={!open || undefined}
        inert={!open}
        data-instant={instant || undefined}
        style={{ gridTemplateRows: open ? "1fr" : "0fr", opacity: open ? 1 : 0 }}
        className="grid transition-[grid-template-rows,opacity] duration-(--duration-popover) ease-out data-instant:transition-none motion-reduce:transition-none"
      >
        {/* rows use inset focus rings: this box clips while it collapses */}
        <div className="min-h-0 overflow-hidden">
          <div className="flex flex-col gap-px pb-4">{children}</div>
        </div>
      </div>
    </div>
  );
}

/** A sidebar link to a built href (pages that do not exist yet still resolve through the shell placeholder). */
export function NavLink({
  href,
  icon,
  exact,
  current,
  nested,
  shortcut,
  count,
  pin,
  children,
}: {
  href: string;
  icon?: ReactNode;
  /** without `current`: active only on this exact path (default: this path and below) */
  exact?: boolean;
  /** whether this is the current page (the env nav decides by the longest matching item) */
  current?: boolean;
  /** one level under the item above: indented, no icon */
  nested?: boolean;
  /** `g` + key jumps here; shown in the rail tooltip */
  shortcut?: string;
  /** a count badge on the right */
  count?: number;
  /** pinnable: the hover button pins or unpins this page */
  pin?: PinEntry;
  children: string;
}) {
  const { rail, pins } = useContext(SidebarContext);
  const pathname = useLocation({ select: (l) => l.pathname });
  const active =
    current ?? (exact ? pathname === href : pathname === href || pathname.startsWith(`${href}/`));
  const link = (
    <Link
      to={href as "/"}
      activeOptions={{ exact: true }}
      data-nav-row
      data-active={active || undefined}
      aria-current={active ? "page" : undefined}
      aria-label={rail ? children : undefined}
      className={cn(
        "flex h-7 w-full min-w-0 shrink-0 items-center gap-1.5 rounded-md ps-[7px] pe-2 font-medium text-sidebar-foreground text-sm outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring focus-visible:ring-inset [&_svg]:size-4 [&_svg]:shrink-0",
        "data-active:bg-sidebar-accent data-active:text-foreground",
        nested && "ps-[29px]",
        pin && pins && "group-hover/row:pe-7",
        rail && "size-8 flex-none justify-center px-0",
      )}
    >
      {!nested && icon}
      <span className={cn("min-w-0 flex-1 truncate", rail && "sr-only")}>{children}</span>
      {count != null && !rail && (
        <span className="shrink-0 text-micro text-muted-foreground tabular-nums group-hover/row:invisible">
          {formatNumber(count)}
        </span>
      )}
    </Link>
  );
  if (rail)
    return (
      <RailTip label={children} hint={shortcut ? `G ${shortcut.toUpperCase()}` : undefined}>
        {link}
      </RailTip>
    );
  if (!pin || !pins) return link;
  const pinned = pins.isPinned(pin.path);
  return (
    <div className="group/row relative flex min-w-0">
      {link}
      {/* not a tab stop (one per row would double the Tab path); the top bar's pin button is the keyboard way */}
      <button
        type="button"
        tabIndex={-1}
        aria-pressed={pinned}
        aria-label={t(pinned ? "shell.unpin" : "shell.pin", { name: children })}
        title={t(pinned ? "shell.unpin" : "shell.pin", { name: children })}
        onClick={() => pins.toggle(pin)}
        className="absolute end-1 top-1/2 flex size-5 -translate-y-1/2 items-center justify-center rounded-sm text-muted-foreground opacity-0 outline-none hover:bg-sidebar-accent hover:text-foreground group-hover/row:opacity-100 [&_svg]:size-3.5"
      >
        {pinned ? <PinOff aria-hidden /> : <Pin aria-hidden />}
      </button>
    </div>
  );
}

// --- footer ---------------------------------------------------------------------------------------------------------

function SidebarFooter({
  me,
  rail,
  onRail,
  onShortcuts,
}: {
  me: Me;
  rail: boolean;
  onRail?: (rail: boolean) => void;
  onShortcuts: () => void;
}) {
  return (
    <div className={cn("flex flex-col gap-1 p-2", rail && "items-center")}>
      <HelpMenu rail={rail} onShortcuts={onShortcuts} />
      <div className={cn("flex min-w-0 items-center gap-0.5", rail && "flex-col gap-1")}>
        <UserMenu me={me} rail={rail} onShortcuts={onShortcuts} />
        <ThemeButton />
        {onRail && (
          <Button
            size="icon-sm"
            variant="ghost"
            className="text-muted-foreground"
            aria-label={rail ? t("shell.expand_sidebar") : t("shell.collapse_sidebar")}
            title={`${rail ? t("shell.expand_sidebar") : t("shell.collapse_sidebar")} ([)`}
            aria-keyshortcuts="["
            onClick={() => onRail(!rail)}
          >
            {rail ? <PanelLeftOpen aria-hidden /> : <PanelLeftClose aria-hidden />}
          </Button>
        )}
      </div>
    </div>
  );
}

function HelpMenu({ rail, onShortcuts }: { rail: boolean; onShortcuts: () => void }) {
  const api = useApi();
  const instance = useQuery(instanceQuery(api)).data;
  const source = instance?.source_url;
  return (
    <Menu>
      <MenuTrigger
        aria-label={rail ? t("shell.help") : undefined}
        title={rail ? t("shell.help") : undefined}
        className={cn(
          "flex h-7 w-full min-w-0 shrink-0 items-center gap-1.5 rounded-md ps-[7px] pe-2 font-medium text-sidebar-foreground text-sm outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent/60 [&_svg]:size-4 [&_svg]:shrink-0",
          rail && "size-8 justify-center px-0",
        )}
      >
        <CircleHelp aria-hidden />
        {!rail && <span className="truncate">{t("shell.help")}</span>}
      </MenuTrigger>
      <MenuPopup side={rail ? "right" : "top"} align="start" className="w-60">
        <MenuGroup>
          {source && (
            <MenuLinkItem href={source} target="_blank" rel="noreferrer">
              <BookOpen aria-hidden />
              {t("shell.docs")}
            </MenuLinkItem>
          )}
          <MenuItem onClick={onShortcuts}>
            <Keyboard aria-hidden />
            {t("shortcuts.title")}
            <MenuShortcut>?</MenuShortcut>
          </MenuItem>
          {source && (
            <MenuLinkItem
              href={`${source.replace(/\/+$/, "")}/releases`}
              target="_blank"
              rel="noreferrer"
            >
              <Sparkles aria-hidden />
              {t("shell.whats_new")}
            </MenuLinkItem>
          )}
        </MenuGroup>
        <MenuSeparator />
        <MenuGroup>
          <MenuGroupLabel className="tabular-nums">
            {instance ? t("shell.version", { version: instance.version }) : "Ket"}
          </MenuGroupLabel>
          {source && (
            // AGPL §13 (08 §9.8): the source of the running build
            <MenuLinkItem href={source} target="_blank" rel="noreferrer">
              <Code2 aria-hidden />
              {t("shell.source")}
            </MenuLinkItem>
          )}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

const isDark = () =>
  typeof document !== "undefined" && document.documentElement.classList.contains("dark");

/** Flips between light and dark (the user menu keeps "System"). */
function ThemeButton() {
  const [dark, setDark] = useState(isDark);
  const label = dark ? t("shell.theme_light") : t("shell.theme_dark");
  return (
    <Button
      size="icon-sm"
      variant="ghost"
      className="text-muted-foreground"
      aria-label={label}
      title={label}
      onClick={() => {
        setTheme(dark ? "light" : "dark");
        setDark(!dark);
      }}
    >
      {dark ? <Sun aria-hidden /> : <Moon aria-hidden />}
    </Button>
  );
}
