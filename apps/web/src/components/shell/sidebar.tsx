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
  useRef,
  useState,
} from "react";
import { EntityIcon } from "@/components/icons/entity-icon";
import { ContextMenu, linkUnder, type MenuAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Kbd } from "@/components/ui/kbd";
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
import { ChromeTips, Tip, TooltipPopup, TooltipPrimitive } from "@/components/ui/tooltip";
import { shortcutText } from "@/lib/actions";
import { useApi, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { findNav, NAV, type NavSection } from "@/lib/nav";
import { can, instanceQuery, type Me, type MeProject } from "@/lib/session";
import { type Pin as PinEntry, type Pins, useRemembered, useSectionOpen } from "@/lib/sidebar";
import { setTheme } from "@/lib/theme";
import { cn } from "@/lib/utils";
import type { Scope } from "./app-shell";
import { EnvPill, ScopeSwitcher } from "./env-switcher";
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
        <ChromeTips>
          <div className="flex h-full min-h-0 flex-col">
            {/* Linear's top: the switcher row (project + env), then search and quick create; the rail stacks them */}
            <div className={cn("flex flex-col gap-1 p-2", rail && "items-center")}>
              <div className={cn("flex min-w-0 items-center gap-0.5", rail && "flex-col gap-1")}>
                <ScopeSwitcher scope={scope} rail={rail} />
                {scope.project && <EnvPill scope={scope} rail={rail} />}
              </div>
              <div className={cn("flex items-center gap-0.5", rail && "flex-col gap-1")}>
                <SearchButton rail={rail} onClick={onSearch} />
                {create && <NewMenu create={create} rail={rail} />}
              </div>
            </div>
            <ScrollArea className="min-h-0 flex-1" scrollFade verticalOnly>
              <ContextMenu
                actions={(at) => [
                  ...linkUnder(at),
                  "separator",
                  pins && pinActionOf(at.target, pins),
                ]}
                onKeyDown={onNavKeys}
                className={cn("flex flex-col gap-0.5 px-2 pt-2 pb-4", rail && "items-center gap-2")}
                render={<nav aria-label={t("shell.nav")} />}
              >
                {nav}
              </ContextMenu>
            </ScrollArea>
            <SidebarFooter me={scope.me} rail={rail} onRail={onRail} onShortcuts={onShortcuts} />
          </div>
        </ChromeTips>
      </LucideProvider>
    </SidebarContext.Provider>
  );
}

/** "Pin to the sidebar" or "Unpin" for the link under the pointer, when its page can be pinned. */
function pinActionOf(target: HTMLElement, pins: Pins): MenuAction | null {
  const el = target.closest<HTMLElement>("[data-pin]");
  const path = el?.dataset.pin;
  if (!el || !path) return null;
  const pinned = pins.pins.find((p) => p.path === path);
  return {
    id: "pin",
    label: t(pinned ? "shell.unpin_page" : "shell.pin_page"),
    icon: pinned ? <PinOff aria-hidden /> : <Pin aria-hidden />,
    onSelect: () => pins.toggle(pinned ?? { path, label: el.dataset.pinLabel ?? path }),
  };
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

/** A label on hover/focus for rail controls, on the right (the label stays their accessible name). */
function RailTip({
  label,
  shortcut,
  children,
}: {
  label: string;
  /** an action id of lib/actions.ts */
  shortcut?: string;
  children: ReactElement;
}) {
  return (
    <Tip label={label} shortcut={shortcut} side="right" sideOffset={8}>
      {children}
    </Tip>
  );
}

function SearchButton({ rail, onClick }: { rail: boolean; onClick: () => void }) {
  if (rail)
    return (
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={`${t("palette.open")} (${shortcutText("palette")})`}
        tooltip={t("palette.open")}
        shortcut="palette"
        tooltipSide="right"
        onClick={onClick}
      >
        <Search aria-hidden />
      </Button>
    );
  return (
    <button
      type="button"
      onClick={onClick}
      aria-keyshortcuts="Meta+K Control+K"
      className="flex h-7 min-w-0 flex-1 items-center gap-1.5 rounded-md ps-[7px] pe-1.5 font-medium text-sidebar-foreground text-sm outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring"
    >
      <Search aria-hidden className="size-4 shrink-0" />
      <span className="flex-1 truncate text-start">{t("palette.open")}</span>
      {/* one keycap, spaced like the menus' shortcuts */}
      <Kbd className="px-1.5">{shortcutText("palette")}</Kbd>
    </button>
  );
}

function NewMenu({ create, rail }: { create: QuickCreate; rail: boolean }) {
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("shell.new")}
            tooltip={t("shell.new")}
            tooltipSide={rail ? "right" : "bottom"}
          />
        }
      >
        <Plus aria-hidden />
      </MenuTrigger>
      <MenuPopup align={rail ? "start" : "end"} side={rail ? "right" : "bottom"} className="w-52">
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
    items: s.items.filter((i) => can(project, i.perm)),
  })).filter((s) => s.items.length > 0);
}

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
        <NavGroup id="pinned" label={t("shell.pinned")} own>
          {pinned.map((p) => {
            const Icon = findNav(p.path)?.item.icon ?? Pin;
            return (
              <NavLink
                key={p.path}
                href={base + p.path}
                icon={p.icon ? <EntityIcon icon={p.icon} size={16} /> : <Icon aria-hidden />}
                current={rest === p.path}
                pin={p}
              >
                {p.label}
              </NavLink>
            );
          })}
        </NavGroup>
      )}
      <SharedPins key={project.id} base={base} rest={rest} project={project} />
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
            {s.items.map((item) => (
              <NavLink
                key={item.to}
                href={base + item.to}
                icon={<item.icon aria-hidden />}
                current={hit?.item.to === item.to}
                shortcut={item.key ? `go:${item.to}` : undefined}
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
          {section.items.map((item) => (
            <MenuLinkItem
              key={item.to}
              render={<Link to={(base + item.to) as "/"} />}
              className={cn(current === item.to && "font-medium")}
              aria-current={current === item.to ? "page" : undefined}
            >
              <item.icon aria-hidden />
              {t(item.label)}
              {item.key && <MenuShortcut>{shortcutText(`go:${item.to}`)}</MenuShortcut>}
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
 * groups. Mouse toggles animate (grid rows + opacity on a spring); keyboard toggles and reduced motion do not.
 * `own` marks a section the member owns (pinned pages, their account): its chevron carries a little more weight.
 */
export function NavGroup({
  id,
  label,
  defaultOpen = true,
  active = false,
  own = false,
  children,
}: {
  id?: string;
  label: string;
  defaultOpen?: boolean;
  active?: boolean;
  own?: boolean;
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
            data-own={own || undefined}
            strokeWidth={own ? 2.25 : undefined}
            className={cn(
              "size-3 shrink-0 text-muted-foreground data-own:text-foreground transition-[rotate] spring-bouncy group-hover/sec:text-foreground data-instant:transition-none",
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
        className="grid transition-[grid-template-rows,opacity] spring-gentle data-instant:transition-none"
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
/**
 * Dashboards pinned for everyone (15 §5.7, `sidebar.pinned` on shared dashboards): a "Dashboards" group in their
 * `position` order, above the sections. Personal pins stay in "Pinned".
 */
function SharedPins({
  base,
  rest,
  project,
}: {
  base: string;
  rest: string | null;
  project: MeProject;
}) {
  const q = useOpQuery<{ dashboards?: { id: string; name: string; icon?: unknown }[] }>(
    "dashboards.list",
    { project_id: project.id, pinned: true },
    { enabled: can(project, "insights:read"), retry: false },
  );
  const list = useRemembered(`dashboards:${project.id}`, q.data?.dashboards);
  if (list.length === 0) return null;
  return (
    <NavGroup id="shared-dashboards" label={t("views.nav_dashboards")}>
      {list.map((d) => (
        <NavLink
          key={d.id}
          href={`${base}/dashboards/${d.id}`}
          icon={
            d.icon ? (
              <EntityIcon icon={d.icon as never} size={16} />
            ) : (
              <LayoutDashboard aria-hidden />
            )
          }
          current={rest === `/dashboards/${d.id}`}
        >
          {d.name}
        </NavLink>
      ))}
    </NavGroup>
  );
}

export function NavLink({
  href,
  icon,
  exact,
  current,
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
  /** the action id of its `g` + key jump (lib/actions.ts); shown in the rail tooltip */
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
      data-pin={pin?.path}
      data-pin-label={pin?.label}
      data-active={active || undefined}
      aria-current={active ? "page" : undefined}
      aria-label={rail ? children : undefined}
      className={cn(
        "flex h-7 w-full min-w-0 shrink-0 items-center gap-1.5 rounded-md ps-[7px] pe-2 font-medium text-sidebar-foreground text-sm outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring focus-visible:ring-inset [&_svg]:size-4 [&_svg]:shrink-0",
        "data-active:bg-sidebar-accent data-active:text-foreground",
        pin && pins && "group-hover/row:pe-7",
        rail && "size-8 flex-none justify-center px-0",
      )}
    >
      {icon}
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
      <RailTip label={children} shortcut={shortcut}>
        {link}
      </RailTip>
    );
  if (!pin || !pins) return link;
  const pinned = pins.isPinned(pin.path);
  return (
    <div className="group/row relative flex min-w-0">
      {link}
      {/* not a tab stop (one per row would double the Tab path); the top bar's pin button is the keyboard way */}
      <Tip label={t(pinned ? "shell.unpin" : "shell.pin", { name: children })}>
        <button
          type="button"
          tabIndex={-1}
          aria-pressed={pinned}
          aria-label={t(pinned ? "shell.unpin" : "shell.pin", { name: children })}
          onClick={() => pins.toggle(pin)}
          className="absolute end-1 top-1/2 flex size-5 -translate-y-1/2 items-center justify-center rounded-sm text-muted-foreground opacity-0 outline-none hover:bg-sidebar-accent hover:text-foreground group-hover/row:opacity-100 [&_svg]:size-3.5"
        >
          {pinned ? <PinOff aria-hidden /> : <Pin aria-hidden />}
        </button>
      </Tip>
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
            aria-expanded={!rail}
            shortcut="sidebar"
            tooltipSide={rail ? "right" : "top"}
            onClick={() => onRail(!rail)}
          >
            <SidebarToggleIcon rail={rail} />
          </Button>
        )}
      </div>
    </div>
  );
}

/**
 * The collapse control's icon shows its state: the panel's chevron points left (collapse) while expanded and turns
 * to point right (expand) in the rail, turning on a spring so the change reads as the panel moving.
 */
function SidebarToggleIcon({ rail }: { rail: boolean }) {
  return (
    <svg
      aria-hidden
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.75}
      strokeLinecap="round"
      strokeLinejoin="round"
      data-rail={rail || undefined}
      data-slot="sidebar-toggle-icon"
      className="group/tog size-4 [&_*]:[vector-effect:non-scaling-stroke]"
    >
      <rect width="18" height="18" x="3" y="3" rx="2" />
      <path d="M9 3v18" />
      <path
        d="m16 15-3-3 3-3"
        className="origin-center transition-[rotate] spring-bouncy [transform-box:fill-box] group-data-rail/tog:rotate-180"
      />
    </svg>
  );
}

// --- resize edge ----------------------------------------------------------------------------------------------------

export const SIDEBAR_MIN = 200;
export const SIDEBAR_MAX = 360;
export const clampSidebarWidth = (w: number) =>
  Math.round(Math.min(SIDEBAR_MAX, Math.max(SIDEBAR_MIN, w)));

/**
 * The sidebar's right edge (DESIGN.md "Sidebar"): hovering shows a hairline and a "drag to resize" hint that
 * follows the pointer, with the `[` shortcut; dragging sets the width (200–360); a click without moving collapses to
 * the rail (or expands it). A focusable separator: ArrowLeft/ArrowRight resize by 16, Enter toggles the rail.
 */
export function SidebarEdge({
  rail,
  width,
  onWidth,
  onRail,
}: {
  rail: boolean;
  width: number;
  onWidth: (w: number) => void;
  onRail: (rail: boolean) => void;
}) {
  const drag = useRef<{ x: number; w: number; moved: boolean } | null>(null);
  const [dragging, setDragging] = useState(false);
  const end = () => {
    drag.current = null;
    setDragging(false);
  };
  return (
    <TooltipPrimitive.Root trackCursorAxis="y" disabled={dragging}>
      <TooltipPrimitive.Trigger
        delay={200}
        render={
          // biome-ignore lint/a11y/useSemanticElements: a focusable splitter has no native element
          <div
            role="separator"
            tabIndex={0}
            aria-orientation="vertical"
            aria-label={t("shell.resize_sidebar")}
            aria-valuemin={SIDEBAR_MIN}
            aria-valuemax={SIDEBAR_MAX}
            aria-valuenow={rail ? undefined : width}
            aria-keyshortcuts="["
            data-slot="sidebar-edge"
            data-dragging={dragging || undefined}
            className="group/edge absolute inset-y-0 -end-1 z-20 hidden w-2 cursor-col-resize touch-none outline-none md:block"
            onPointerDown={(e) => {
              if (e.button !== 0) return;
              e.preventDefault();
              e.currentTarget.setPointerCapture?.(e.pointerId);
              drag.current = { x: e.clientX, w: width, moved: false };
            }}
            onPointerMove={(e) => {
              const d = drag.current;
              if (!d) return;
              const dx = e.clientX - d.x;
              if (!d.moved && Math.abs(dx) < 3) return;
              // a drag on the rail is not a click: releasing it must not expand
              d.moved = true;
              if (rail) return;
              setDragging(true);
              onWidth(clampSidebarWidth(d.w + dx));
            }}
            onPointerUp={() => {
              const d = drag.current;
              end();
              if (d && !d.moved) onRail(!rail);
            }}
            onPointerCancel={end}
            onKeyDown={(e) => {
              if (e.key === "Enter" || e.key === " ") {
                e.preventDefault();
                onRail(!rail);
              } else if (!rail && (e.key === "ArrowLeft" || e.key === "ArrowRight")) {
                e.preventDefault();
                onWidth(clampSidebarWidth(width + (e.key === "ArrowRight" ? 16 : -16)));
              }
            }}
          >
            <span
              aria-hidden
              className="absolute inset-y-3 start-1/2 w-0.5 -translate-x-1/2 rounded-full group-hover/edge:bg-gray-600 group-focus-visible/edge:bg-ring group-data-dragging/edge:bg-ring"
            />
          </div>
        }
      />
      <TooltipPopup side="right" sideOffset={6}>
        <span className="flex items-center gap-2">
          {rail ? t("shell.edge_expand") : t("shell.edge_hint")}
          <kbd className="font-sans text-muted-foreground">{shortcutText("sidebar")}</kbd>
        </span>
      </TooltipPopup>
    </TooltipPrimitive.Root>
  );
}

function HelpMenu({ rail, onShortcuts }: { rail: boolean; onShortcuts: () => void }) {
  const api = useApi();
  const instance = useQuery(instanceQuery(api)).data;
  const source = instance?.source_url;
  // the docs site when one is set (30 §14.6), else the docs in the source repository
  const docs = instance?.docs_url || source;
  const trigger = (
    <MenuTrigger
      aria-label={rail ? t("shell.help") : undefined}
      className={cn(
        "flex h-7 w-full min-w-0 shrink-0 items-center gap-1.5 rounded-md ps-[7px] pe-2 font-medium text-sidebar-foreground text-sm outline-none hover:bg-sidebar-accent/60 hover:text-foreground focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent/60 [&_svg]:size-4 [&_svg]:shrink-0",
        rail && "size-8 justify-center px-0",
      )}
    >
      <CircleHelp aria-hidden />
      {!rail && <span className="truncate">{t("shell.help")}</span>}
    </MenuTrigger>
  );
  return (
    <Menu>
      {rail ? <RailTip label={t("shell.help")}>{trigger}</RailTip> : trigger}
      <MenuPopup side={rail ? "right" : "top"} align="start" className="w-60">
        <MenuGroup>
          {docs && (
            <MenuLinkItem href={docs} target="_blank" rel="noreferrer">
              <BookOpen aria-hidden />
              {t("shell.docs")}
            </MenuLinkItem>
          )}
          <MenuItem onClick={onShortcuts}>
            <Keyboard aria-hidden />
            {t("shortcuts.title")}
            <MenuShortcut>{shortcutText("shortcuts")}</MenuShortcut>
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
      onClick={() => {
        setTheme(dark ? "light" : "dark");
        setDark(!dark);
      }}
    >
      {dark ? <Sun aria-hidden /> : <Moon aria-hidden />}
    </Button>
  );
}
