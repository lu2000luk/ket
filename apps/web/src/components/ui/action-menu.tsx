// The action list of a thing (DESIGN.md "Context menus"): one `ActionList` draws its context menu (`ContextMenu`:
// right click, long press, Shift+F10, the Menu key) and its "…" button (`ActionMenu`), so nothing is reachable by one
// of them only. Write the list with the most used action first: the first items are the nearest to the pointer and the
// fastest to hit. Destructive items always go last, after a separator, and always say how they are guarded.
import { ContextMenu as ContextMenuPrimitive } from "@base-ui/react/context-menu";
import { Link } from "@tanstack/react-router";
import { Copy, Ellipsis, ExternalLink, Link2 } from "lucide-react";
import { type ComponentProps, createContext, Fragment, type MouseEvent, type ReactElement, type ReactNode, useState } from "react";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { writeClipboard } from "@/components/ui/copy-value";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuLinkItem,
  MenuPanel,
  MenuPopup,
  MenuSeparator,
  MenuShortcut,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { TableCell, TableRow } from "@/components/ui/table";
import { actionOf, isMac, shortcutText } from "@/lib/actions";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn, pinnedCell } from "@/lib/utils";

export interface ActionConfirm {
  title: string;
  description: ReactNode;
  /** the confirming button (default: the action's label) */
  action?: string;
  /** what must be typed first, when it cannot be undone */
  typed?: string;
}

interface ActionBase {
  /** unique in its list; a page's action replaces a built-in one with the same id ("open", "copy-id"…) */
  id: string;
  label: string;
  icon?: ReactNode;
  /** the name of its button in a row (`ActionRow`), when the label does not say on what: "Delete secret API_KEY" */
  name?: string;
  /** it runs now: its button in a row shows it */
  pending?: boolean;
  /** an action id of lib/actions.ts, or literal keys ("C") */
  shortcut?: string;
  /** why it cannot run now, shown under the label (true: a reason the row already shows) */
  disabled?: string | boolean;
}

interface LinkAction {
  /** a path of the app, or a full URL: it opens in place of `onSelect`, so nothing can ask first */
  href: string;
  newTab?: boolean;
  onSelect?: never;
  confirm?: never;
  destructive?: false;
  checked?: never;
  items?: never;
}

interface RunAction {
  /** a returned promise keeps the confirmation open until it settles */
  onSelect?: () => unknown;
  /** a toggle or one of a set of choices */
  checked?: boolean;
  /** one level of submenu, at most about eight items */
  items?: ActionList;
  href?: undefined;
  newTab?: never;
}

/** `confirm: "dialog"`: `onSelect` opens its own dialog; `"undo"`: it runs at once and its toast offers Undo. */
export type MenuAction = ActionBase &
  (
    | LinkAction
    | (RunAction &
        (
          | { destructive?: false; confirm?: ActionConfirm }
          | { destructive: true; confirm: ActionConfirm | "dialog" | "undo" }
        ))
  );

export type ActionList = readonly (
  | MenuAction
  | { heading: string }
  | "separator"
  | false
  | null
  | undefined
  | ""
)[];

interface Group {
  heading?: string;
  items: MenuAction[];
}

/** The groups a menu shows, separators between them: empty ones dropped, destructive items gathered at the end. */
export function actionGroups(list: ActionList): Group[] {
  const groups: Group[] = [{ items: [] }];
  const last: MenuAction[] = [];
  for (const a of list) {
    if (!a) continue;
    if (a === "separator") groups.push({ items: [] });
    else if ("heading" in a) groups.push({ heading: a.heading, items: [] });
    else if (a.destructive) last.push(a);
    else groups[groups.length - 1].items.push(a);
  }
  return [...groups, { items: last }].filter((g) => g.items.length > 0);
}

// --- common actions ------------------------------------------------------------------------------------------------

/** Copies `text` (a function: read when chosen) and says so. */
export const copyAction = (
  id: string,
  label: string,
  text: string | (() => string),
): MenuAction => ({
  id,
  label,
  icon: <Copy aria-hidden />,
  onSelect: () =>
    writeClipboard(typeof text === "string" ? text : text()).then(
      () => void toast.success(t("copy.copied")),
      () => void toast.error(new Error(t("json.copy_failed"))),
    ),
});

/** "Open in new tab" and "Copy link" of a page of the app. */
export const linkActions = (href: string): MenuAction[] => [
  {
    id: "new-tab",
    label: t("menu.new_tab"),
    icon: <ExternalLink aria-hidden />,
    href,
    newTab: true,
  },
  {
    ...copyAction(
      "copy-link",
      t("menu.copy_link"),
      () => new URL(href, globalThis.location.href).href,
    ),
    icon: <Link2 aria-hidden />,
  },
];

/** The link actions of the link under the pointer, for a `ContextMenu` around a whole nav. */
export const linkUnder = ({ target }: At): ActionList => {
  const href = target.closest("a[href]")?.getAttribute("href");
  return href ? linkActions(href) : [];
};

// --- drawing -------------------------------------------------------------------------------------------------------

/** Runs an action, asking first when it has a confirmation. Render the returned node next to the menu. */
export function useActionRunner(): [(a: MenuAction) => void, ReactNode] {
  const [ask, setAsk] = useState<MenuAction | null>(null);
  const [open, setOpen] = useState(false);
  const run = (a: MenuAction) => {
    if (typeof a.confirm !== "object") return void a.onSelect?.();
    setAsk(a);
    setOpen(true);
  };
  const c = ask?.confirm;
  const dialog = ask && typeof c === "object" && (
    <ConfirmDialog
      open={open}
      onOpenChange={setOpen}
      title={c.title}
      description={c.description}
      confirmLabel={c.action ?? ask.label}
      typed={c.typed}
      destructive={!!ask.destructive}
      onConfirm={() => ask.onSelect?.()}
    />
  );
  return [run, dialog];
}

/** The items of an action list, inside any menu popup. */
export function ActionItems({
  actions,
  run,
}: {
  actions: ActionList;
  run: (a: MenuAction) => void;
}) {
  return actionGroups(actions).map((g, i) => (
    // biome-ignore lint/suspicious/noArrayIndexKey: groups are positional
    <Fragment key={i}>
      {i > 0 && <MenuSeparator />}
      <MenuGroup>
        {g.heading && <MenuGroupLabel>{g.heading}</MenuGroupLabel>}
        {g.items.map((a) => (
          <Item key={a.id} a={a} run={run} />
        ))}
      </MenuGroup>
    </Fragment>
  ));
}

function Item({ a, run }: { a: MenuAction; run: (a: MenuAction) => void }) {
  const disabled = !!a.disabled;
  const keys = a.shortcut && (actionOf(a.shortcut) ? shortcutText(a.shortcut) : a.shortcut);
  // the reason stays readable: everything but it is dimmed
  const why = typeof a.disabled === "string";
  const dim = why
    ? "data-disabled:opacity-100 data-disabled:[&_:is(svg,kbd,[data-label])]:opacity-64"
    : undefined;
  const body = (
    <>
      {a.icon}
      <span className="flex min-w-0 flex-col">
        <span data-label className="truncate">
          {a.label}
        </span>
        {why && (
          <span className="text-balance text-meta text-muted-foreground">{a.disabled}</span>
        )}
      </span>
      {keys && <MenuShortcut aria-hidden>{keys}</MenuShortcut>}
    </>
  );
  if (a.items)
    return (
      <MenuSub>
        <MenuSubTrigger disabled={disabled} className={dim}>{body}</MenuSubTrigger>
        <MenuSubPopup className="max-h-96">
          <ActionItems actions={a.items} run={run} />
        </MenuSubPopup>
      </MenuSub>
    );
  if (a.checked !== undefined)
    return (
      <MenuCheckboxItem
        checked={a.checked}
        disabled={disabled}
        closeOnClick
        className={dim}
        onCheckedChange={() => run(a)}
      >
        <span className="flex min-w-0 items-center gap-2 [&>svg]:text-muted-foreground">{body}</span>
      </MenuCheckboxItem>
    );
  if (a.href && !disabled)
    return a.newTab || !a.href.startsWith("/") ? (
      <MenuLinkItem href={a.href} target={a.newTab ? "_blank" : undefined} rel="noreferrer">
        {body}
      </MenuLinkItem>
    ) : (
      <MenuLinkItem render={<Link to={a.href as "/"} />}>{body}</MenuLinkItem>
    );
  return (
    <MenuItem
      variant={a.destructive ? "destructive" : "default"}
      disabled={disabled}
      className={dim}
      onClick={() => run(a)}
    >
      {body}
    </MenuItem>
  );
}

/** The trailing "…" button of a header, card or row: the same list as its context menu. Nothing without actions. */
export function ActionMenu({
  actions,
  label = t("page.more_actions"),
  size = "icon",
  variant = "ghost",
  align = "end",
  disabled,
  className,
}: {
  actions: ActionList;
  label?: string;
  size?: "icon" | "icon-sm" | "icon-xs";
  variant?: "ghost" | "outline";
  align?: "start" | "end";
  disabled?: boolean;
  className?: string;
}) {
  const [run, dialog] = useActionRunner();
  if (actionGroups(actions).length === 0) return null;
  return (
    <>
      <Menu>
        <MenuTrigger
          disabled={disabled}
          render={<Button variant={variant} size={size} aria-label={label} className={className} />}
        >
          <Ellipsis aria-hidden />
        </MenuTrigger>
        <MenuPopup align={align}>
          <ActionItems actions={actions} run={run} />
        </MenuPopup>
      </Menu>
      {dialog}
    </>
  );
}

/**
 * A row of a plain `Table`: `actions` are the buttons of its last cell and the first part of its context menu, `menu`
 * the rest of the menu (copies of what the row shows). Without `actions` the row has no such cell.
 */
export function ActionRow({
  actions,
  menu = [],
  children,
  ...props
}: ComponentProps<typeof TableRow> & { actions?: ActionList; menu?: ActionList }) {
  const [run, dialog] = useActionRunner();
  return (
    <>
      <ContextMenu
        actions={[...(actions ?? []), "separator", ...menu]}
        render={<TableRow {...props} />}
      >
        {children}
        {actions && (
          <TableCell
            className={cn(
              pinnedCell,
              "end-0 bg-background in-data-[slot=card]:bg-card [tr:hover>&]:bg-inherit",
            )}
          >
            <div className="flex justify-end gap-2">
              {actionGroups(actions).flatMap((g) =>
                g.items.map((a) => (
                  <Button
                    key={a.id}
                    size="xs"
                    variant={a.destructive ? "destructive-outline" : "outline"}
                    aria-label={a.name}
                    loading={a.pending}
                    disabled={!!a.disabled}
                    onClick={() => run(a)}
                  >
                    {a.label}
                  </Button>
                )),
              )}
            </div>
          </TableCell>
        )}
      </ContextMenu>
      {dialog}
    </>
  );
}

/** The actions of the tile a card or chart fills: they follow its own in its context menu. */
export const CardActions = createContext<ActionList>([]);

/** Where a context menu was asked for. */
export interface At {
  target: HTMLElement;
  x: number;
  y: number;
  /** the Menu key or Shift+F10 on the focused element: `x` and `y` are only near it */
  keyboard: boolean;
}

function at(e: Event): At {
  const p = "touches" in e ? (e as TouchEvent).touches[0] : (e as globalThis.MouseEvent);
  return {
    target: e.target as HTMLElement,
    x: p?.clientX ?? 0,
    y: p?.clientY ?? 0,
    // macOS sends a control-click with button 0
    keyboard: "button" in e && e.button !== 2 && !(e as globalThis.MouseEvent).ctrlKey,
  };
}

/** Whether the browser's own menu is the useful one: Shift+right click, a text field, or selected text. */
function browserMenu(e: { target: EventTarget; shiftKey: boolean; button?: number }): boolean {
  const el = e.target as HTMLElement;
  if (e.shiftKey && e.button === 2) return true;
  if (el.closest("input, textarea, select, [contenteditable]:not([contenteditable=false])"))
    return true;
  const s = globalThis.getSelection?.();
  return !!s && !s.isCollapsed && s.containsNode(el, true);
}

/**
 * Gives `children` a context menu of `actions`, drawn like every other menu and growing from the pointer. A function
 * gets what was clicked, so one `ContextMenu` serves a whole table, nav or chart. Nested ones work: the innermost
 * wins. With no action for the target, on a text field and on selected text the browser's menu opens as usual.
 */
export function ContextMenu({
  actions,
  onOpenChange,
  className,
  children,
  ...props
}: Omit<ContextMenuPrimitive.Trigger.Props, "children" | "className"> & {
  actions: ActionList | ((at: At) => ActionList);
  /** what the menu was opened on, and null when it closes */
  onOpenChange?: (at: At | null) => void;
  className?: string;
  children?: ReactNode;
}): ReactElement {
  // state, not a ref: the items are built in this render, from the target just clicked and the latest closures
  const [where, setWhere] = useState<At | null>(null);
  const [run, dialog] = useActionRunner();
  const listAt = (a: At) => (typeof actions === "function" ? actions(a) : actions);
  return (
    <>
      <ContextMenuPrimitive.Root
        disabled={typeof actions !== "function" && actionGroups(actions).length === 0}
        onOpenChange={(open, details) => {
          if (!open) return onOpenChange?.(null);
          const next = at(details.event);
          if (actionGroups(listAt(next)).length === 0) return details.cancel();
          setWhere(next);
          onOpenChange?.(next);
        }}
      >
        <ContextMenuPrimitive.Trigger
          {...props}
          // a long press opens the menu instead of selecting text
          className={cn("pointer-coarse:select-none", className)}
          onContextMenu={(e) => {
            props.onContextMenu?.(e);
            // a dialog opened from inside bubbles here through React, not through the page
            if (!e.currentTarget.contains(e.target as Node)) return e.preventBaseUIHandler();
            if (browserMenu(e) || actionGroups(listAt(at(e.nativeEvent))).length === 0) {
              // Base UI prevents the browser's menu from a listener on the document
              e.stopPropagation();
              e.preventBaseUIHandler();
            }
          }}
          onTouchStart={(e) => {
            props.onTouchStart?.(e);
            if (!e.currentTarget.contains(e.target as Node)) return e.preventBaseUIHandler();
            // Base UI times the long press itself and never asks `onContextMenu`
            if (browserMenu(e) || actionGroups(listAt(at(e.nativeEvent))).length === 0) {
              e.stopPropagation();
              e.preventBaseUIHandler();
            }
          }}
          onKeyDown={(e) => {
            props.onKeyDown?.(e);
            // Windows and Linux send `contextmenu` for Shift+F10 and the Menu key themselves
            if (!isMac() || e.key !== "F10" || !e.shiftKey) return;
            e.preventDefault();
            e.stopPropagation();
            const el = e.target as HTMLElement;
            const r = el.getBoundingClientRect();
            el.dispatchEvent(
              new globalThis.MouseEvent("contextmenu", {
                bubbles: true,
                cancelable: true,
                clientX: r.left + 16,
                clientY: Math.min(r.bottom, r.top + 32),
              }),
            );
          }}
        >
          {children}
        </ContextMenuPrimitive.Trigger>
        <ContextMenuPrimitive.Portal>
          <ContextMenuPrimitive.Positioner className="z-50">
            {/* the keyboard's menu is there at once (DESIGN.md "Motion"); Base UI takes every right click for the
                keyboard's too, since a `contextmenu` event has no click count */}
            <MenuPanel
              className={
                where?.keyboard
                  ? "transition-none"
                  : "data-[instant=click]:transition-[scale,opacity]"
              }
            >
              {where && <ActionItems actions={listAt(where)} run={run} />}
            </MenuPanel>
          </ContextMenuPrimitive.Positioner>
        </ContextMenuPrimitive.Portal>
      </ContextMenuPrimitive.Root>
      {dialog}
    </>
  );
}
