// The one JSON viewer (DESIGN.md "Code and logs" → JSON), in the style of the Chrome devtools object inspector:
// collapsible objects and arrays with a one-line preview (`{a: 1, b: …}`, `(3) [1, 2, 3]`), syntax colors from the
// theme tokens, children rendered only when opened (and in ranges of 100 for long collections), copy value or path
// (C / P on a row, or the context menu) and the tree keyboard pattern (arrows, Home/End, Enter). Rows are flat
// siblings with `aria-level`, so the focus ring covers one line.
import { ContextMenu } from "@base-ui/react/context-menu";
import { Check, ChevronRight, Copy, LucideProvider } from "lucide-react";
import {
  createContext,
  type KeyboardEvent,
  type ReactNode,
  useContext,
  useMemo,
  useState,
} from "react";
import { Button } from "@/components/ui/button";
import { MenuItem, MenuShortcut } from "@/components/ui/menu";
import { shortcutText } from "@/lib/actions";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn, popupMotion } from "@/lib/utils";

/** children per range row: a longer object or array opens as ranges (`[0 … 99]`), nested by 100s */
const CHUNK = 100;
/** a longer string shows this much and a "…" button for the rest */
const STRING_MAX = 500;
/** characters a one-line preview spends before it elides with `…` */
const PREVIEW_CHARS = 72;

type Seg = string | number;
type Target = { value: unknown; path: Seg[] | null };

const isObj = (v: unknown): v is Record<string, unknown> | unknown[] =>
  v !== null && typeof v === "object";
const IDENT = /^[A-Za-z_$][\w$]*$/;

/** A JS property path: `user.tags[0]["content-type"]` (empty for the root). */
export function jsonPath(path: Seg[]): string {
  return path
    .map((s, i) =>
      typeof s === "number"
        ? `[${s}]`
        : IDENT.test(s)
          ? i === 0
            ? s
            : `.${s}`
          : `[${JSON.stringify(s)}]`,
    )
    .join("");
}

/** What "Copy value" puts on the clipboard: strings as they are, everything else as pretty JSON. */
export const copyText = (v: unknown): string =>
  typeof v === "string" ? v : v === undefined ? "undefined" : JSON.stringify(v, null, 2);

/** A string that holds a JSON object or array, parsed; anything else as it is (bodies stored as text). */
export function parseJsonish(v: unknown): unknown {
  if (typeof v !== "string") return v;
  const s = v.trim();
  if (!(s.startsWith("{") || s.startsWith("["))) return v;
  try {
    return JSON.parse(s);
  } catch {
    return v;
  }
}

/** Writes to the clipboard; fails (toasts) where there is none, e.g. a self-host served over plain http. */
function writeClipboard(text: string): Promise<void> {
  return navigator.clipboard ? navigator.clipboard.writeText(text) : Promise.reject(new Error("no clipboard"));
}

function copy(text: string) {
  void writeClipboard(text).then(
    () => toast.success(t("json.copied")),
    () => toast.error(new Error(t("json.copy_failed"))),
  );
}

// ---- values ------------------------------------------------------------------------------------------------------

function Str({ s, full = false }: { s: string; full?: boolean }) {
  const [own, setAll] = useState(false);
  const long = !(full || own) && s.length > STRING_MAX;
  return (
    <span className="text-syntax-string">
      {JSON.stringify(long ? s.slice(0, STRING_MAX) : s)}
      {long && (
        <button
          type="button"
          tabIndex={-1}
          onClick={(e) => {
            e.stopPropagation();
            setAll(true);
          }}
          className="ms-1 rounded-sm px-1 text-muted-foreground hover:bg-accent hover:text-foreground"
        >
          {t("json.more_chars", { n: s.length - STRING_MAX })}
        </button>
      )}
    </span>
  );
}

/** A primitive in its syntax color. */
export function JsonLeaf({ value, full }: { value: unknown; full?: boolean }) {
  if (typeof value === "string") return <Str s={value} full={full} />;
  if (typeof value === "number" || typeof value === "bigint")
    return <span className="text-syntax-number">{String(value)}</span>;
  if (typeof value === "boolean") return <span className="text-syntax-boolean">{String(value)}</span>;
  return <span className="text-muted-foreground">{value === null ? "null" : "undefined"}</span>;
}

const count = (v: Record<string, unknown> | unknown[]) =>
  Array.isArray(v) ? v.length : Object.keys(v).length;

/** A value inside a preview: primitives clipped, objects as `{…}`, arrays as `Array(n)`. */
function Short({ v }: { v: unknown }) {
  if (Array.isArray(v)) return <span>{`Array(${v.length})`}</span>;
  if (isObj(v)) return <span>{count(v) ? "{…}" : "{}"}</span>;
  if (typeof v === "string")
    return (
      <span className="text-syntax-string">
        {JSON.stringify(v.length > 24 ? `${v.slice(0, 23)}…` : v)}
      </span>
    );
  return <JsonLeaf value={v} />;
}

const shortLen = (v: unknown): number =>
  Array.isArray(v)
    ? 8
    : isObj(v)
      ? 3
      : typeof v === "string"
        ? Math.min(v.length, 24) + 2
        : String(v).length;

/** The one-line preview of an object or array: `{a: 1, b: "x", …}` or `(3) [1, 2, 3]`, with its count. */
function JsonPreview({ value }: { value: Record<string, unknown> | unknown[] }) {
  const arr = Array.isArray(value);
  const keys = arr ? null : Object.keys(value);
  const n = arr ? value.length : (keys?.length ?? 0);
  const parts: ReactNode[] = [];
  let used = 0;
  let i = 0;
  for (; i < n && used < PREVIEW_CHARS; i++) {
    const k = keys ? keys[i] : null;
    const v = arr ? value[i] : (value as Record<string, unknown>)[k as string];
    used += shortLen(v) + (k ? k.length + 2 : 0) + 2;
    parts.push(
      <span key={i}>
        {i > 0 && ", "}
        {k !== null && <span className="text-syntax-key">{IDENT.test(k) ? k : JSON.stringify(k)}</span>}
        {k !== null && ": "}
        <Short v={v} />
      </span>,
    );
  }
  const more = i < n;
  return (
    <span className="text-muted-foreground">
      {arr && <span>{`(${n}) `}</span>}
      <span className="text-foreground">{arr ? "[" : "{"}</span>
      <span>{parts}</span>
      {more && ", …"}
      <span className="text-foreground">{arr ? "]" : "}"}</span>
      {!arr && more && <span>{` ${t(n === 1 ? "json.key" : "json.keys", { n })}`}</span>}
    </span>
  );
}

// ---- the tree ----------------------------------------------------------------------------------------------------

type Ctx = {
  depth: number;
  rows: WeakMap<Element, Target>;
  /** the row that holds the tab stop (roving tabindex) */
  current: { el: HTMLElement | null };
};
const TreeCtx = createContext<Ctx | null>(null);

const items = (from: HTMLElement) =>
  Array.from(
    from.closest('[role="tree"]')?.querySelectorAll<HTMLElement>('[role="treeitem"]') ?? [],
  );

function Row({
  name,
  value,
  path,
  level,
  range,
}: {
  name?: Seg;
  value: unknown;
  path: Seg[] | null;
  level: number;
  /** a range row of a long collection: `[from, to)` of the parent's children */
  range?: [number, number];
}) {
  const ctx = useContext(TreeCtx) as Ctx;
  const expandable = range !== undefined || (isObj(value) && count(value) > 0);
  const [open, setOpen] = useState(expandable && !range && level <= ctx.depth);
  // a cut long string: Enter/Space shows the rest, like its "… n more" button
  const [full, setFull] = useState(false);
  const cut = typeof value === "string" && value.length > STRING_MAX && !full;

  function onKeyDown(e: KeyboardEvent<HTMLDivElement>) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const el = e.currentTarget;
    const all = items(el);
    const i = all.indexOf(el);
    const go = (j: number) => all[Math.max(0, Math.min(all.length - 1, j))]?.focus();
    const key = e.key.length === 1 ? e.key.toLowerCase() : e.key;
    switch (key) {
      case "ArrowDown":
        go(i + 1);
        break;
      case "ArrowUp":
        go(i - 1);
        break;
      case "Home":
        go(0);
        break;
      case "End":
        go(all.length - 1);
        break;
      case "ArrowRight":
        if (expandable && !open) setOpen(true);
        else if (open) go(i + 1);
        break;
      case "ArrowLeft":
        if (open) setOpen(false);
        else
          for (let j = i - 1; j >= 0; j--)
            if (Number(all[j].getAttribute("aria-level")) < level) {
              all[j].focus();
              break;
            }
        break;
      case "Enter":
      case " ":
        if (expandable) setOpen(!open);
        else if (cut) setFull(true);
        break;
      case "c":
        if (range) return;
        copy(copyText(value));
        break;
      case "p":
        if (!path?.length) return;
        copy(jsonPath(path));
        break;
      default:
        return;
    }
    e.preventDefault();
    e.stopPropagation();
  }

  const label =
    name === undefined ? null : range ? (
      <span className="text-muted-foreground">{`[${range[0]} … ${range[1] - 1}]`}</span>
    ) : (
      <>
        <span className={typeof name === "number" ? "text-muted-foreground" : "text-syntax-key"}>
          {typeof name === "number" || IDENT.test(name) ? name : JSON.stringify(name)}
        </span>
        <span className="text-muted-foreground">: </span>
      </>
    );

  return (
    <>
      <div
        role="treeitem"
        aria-level={level}
        aria-expanded={expandable ? open : undefined}
        aria-selected={false}
        // the first row holds the tab stop until another row is focused (roving tabindex, set on focus below)
        tabIndex={level === 1 ? 0 : -1}
        ref={(el) => {
          if (el && !range) ctx.rows.set(el, { value, path });
        }}
        onFocus={(e) => {
          const el = e.currentTarget;
          if (ctx.current.el && ctx.current.el !== el) ctx.current.el.tabIndex = -1;
          el.tabIndex = 0;
          ctx.current.el = el;
        }}
        onKeyDown={onKeyDown}
        // a drag that selects text (to copy a key by mouse) does not toggle the row
        onClick={
          expandable ? () => window.getSelection()?.isCollapsed !== false && setOpen(!open) : undefined
        }
        style={{ paddingInlineStart: `${(level - 1) * 12 + 2}px` }}
        className={cn(
          // the focused row is filled with a 2px ring-colored bar at its start (Chrome's selected row), not boxed
          "relative flex min-w-0 items-start rounded-sm pe-1 outline-none hover:bg-accent/60 focus-visible:bg-accent focus-visible:before:absolute focus-visible:before:inset-y-0 focus-visible:before:start-0 focus-visible:before:w-0.5 focus-visible:before:bg-ring",
          expandable && "cursor-default",
        )}
      >
        <span aria-hidden className="inline-flex h-lh w-3.5 shrink-0 items-center">
          {expandable && (
            <ChevronRight className={cn("size-3 text-muted-foreground", open && "rotate-90")} />
          )}
        </span>
        {/* an object's preview stays one line (cut with …); a primitive wraps, it is the whole value */}
        <span className={cn("min-w-0", expandable ? "truncate" : "[overflow-wrap:anywhere]")}>
          {label}
          {range ? null : isObj(value) ? <JsonPreview value={value} /> : <JsonLeaf value={value} full={full} />}
        </span>
      </div>
      {open && (
        <Children
          value={range ? null : (value as Record<string, unknown> | unknown[])}
          parent={range ? (value as Record<string, unknown> | unknown[]) : null}
          from={range?.[0]}
          to={range?.[1]}
          path={path}
          level={level + 1}
        />
      )}
    </>
  );
}

/** The children of an object or array (or of one range of them), in ranges once there are more than CHUNK. */
function Children({
  value,
  parent,
  from = 0,
  to,
  path,
  level,
}: {
  value: Record<string, unknown> | unknown[] | null;
  /** set for a range row: the collection the range belongs to */
  parent: Record<string, unknown> | unknown[] | null;
  from?: number;
  to?: number;
  path: Seg[] | null;
  level: number;
}) {
  const coll = (value ?? parent) as Record<string, unknown> | unknown[];
  const keys = useMemo(() => (Array.isArray(coll) ? null : Object.keys(coll)), [coll]);
  const end = to ?? (keys ? keys.length : (coll as unknown[]).length);
  const n = end - from;
  if (n > CHUNK) {
    let size = CHUNK;
    while (n / size > CHUNK) size *= CHUNK;
    const out: ReactNode[] = [];
    for (let s = from; s < end; s += size) {
      const e = Math.min(s + size, end);
      out.push(
        <Row key={`r${s}`} name={s} value={coll} path={path} level={level} range={[s, e]} />,
      );
    }
    return <>{out}</>;
  }
  const out: ReactNode[] = [];
  for (let i = from; i < end; i++) {
    const k: Seg = keys ? keys[i] : i;
    const v = keys ? (coll as Record<string, unknown>)[k as string] : (coll as unknown[])[i];
    out.push(<Row key={String(k)} name={k} value={v} path={path && [...path, k]} level={level} />);
  }
  return <>{out}</>;
}

/**
 * A JSON value as a Chrome-devtools-style tree. `framed` (default) draws the bordered, scrolling block with a copy
 * button; `framed={false}` is the bare tree for a log line or a table cell. `expandDepth` levels start open (1 =
 * the root; 0 when bare).
 */
export function JsonInspector({
  value,
  label,
  framed = true,
  expandDepth = framed ? 1 : 0,
  maxHeight,
  className,
}: {
  value: unknown;
  label: string;
  framed?: boolean;
  expandDepth?: number;
  /** the framed block's scroll height (default 24rem) */
  maxHeight?: string;
  className?: string;
}) {
  const ctx = useMemo<Ctx>(
    () => ({ depth: expandDepth, rows: new WeakMap(), current: { el: null } }),
    [expandDepth],
  );
  // state, not a ref: the menu items are built in this render and must see the row just right-clicked
  const [target, setTarget] = useState<Target | null>(null);
  const [copied, setCopied] = useState(false);

  const tree = (
    <ContextMenu.Root>
      <ContextMenu.Trigger
        render={
          <div
            role="tree"
            aria-label={label}
            className={cn(
              "min-w-0 font-mono text-mono",
              framed
                ? "max-h-96 overflow-auto rounded-lg border bg-muted/50 py-2 pe-10 ps-1"
                : "inline-flex max-w-full flex-col align-top",
              className,
            )}
            style={framed && maxHeight ? { maxHeight } : undefined}
          />
        }
        onContextMenu={(e) => {
          const row = (e.target as HTMLElement).closest<HTMLElement>('[role="treeitem"]');
          setTarget(row ? (ctx.rows.get(row) ?? null) : { value, path: [] });
          row?.focus();
        }}
      >
        <TreeCtx.Provider value={ctx}>
          <Row value={value} path={[]} level={1} />
        </TreeCtx.Provider>
      </ContextMenu.Trigger>
      <ContextMenu.Portal>
        <ContextMenu.Positioner className="z-50">
          <ContextMenu.Popup
            className={cn(
              popupMotion,
              "min-w-45 rounded-xl border border-popover-border bg-popover p-1 outline-none",
            )}
          >
            <LucideProvider strokeWidth={1.5} nonScalingStroke>
              <MenuItem
                disabled={!target}
                onClick={() => target && copy(copyText(target.value))}
              >
                {t("json.copy_value")}
                <MenuShortcut>{shortcutText("json:copy")}</MenuShortcut>
              </MenuItem>
              <MenuItem
                disabled={!target?.path?.length}
                onClick={() => target?.path && copy(jsonPath(target.path))}
              >
                {t("json.copy_path")}
                <MenuShortcut>{shortcutText("json:path")}</MenuShortcut>
              </MenuItem>
            </LucideProvider>
          </ContextMenu.Popup>
        </ContextMenu.Positioner>
      </ContextMenu.Portal>
    </ContextMenu.Root>
  );
  if (!framed) return tree;
  return (
    <div className="relative min-w-0">
      {tree}
      <Button
        size="icon-xs"
        variant="ghost"
        className="absolute end-2 top-2"
        aria-label={t("json.copy_all", { what: label })}
        onClick={() =>
          void writeClipboard(copyText(value)).then(
            () => {
              setCopied(true);
              setTimeout(() => setCopied(false), 1500);
            },
            () => toast.error(new Error(t("json.copy_failed"))),
          )
        }
      >
        {copied ? <Check aria-hidden /> : <Copy aria-hidden />}
      </Button>
    </div>
  );
}

// ---- JSON inside text ---------------------------------------------------------------------------------------------

/**
 * Splits a log line into text and the JSON objects/arrays in it (`user {"id":1}` → ["user ", {id: 1}]): console
 * lines join their arguments with spaces, so a logged object arrives as JSON inside the text.
 */
export function splitJson(text: string): (string | Record<string, unknown> | unknown[])[] {
  const out: (string | Record<string, unknown> | unknown[])[] = [];
  let last = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if ((c !== "{" && c !== "[") || (i > 0 && !/\s/.test(text[i - 1]))) continue;
    const end = closing(text, i);
    if (end < 0) continue;
    let v: unknown;
    try {
      v = JSON.parse(text.slice(i, end + 1));
    } catch {
      continue;
    }
    // "[200] OK" or "[0] done" is text, not a one-item array
    if (!isObj(v) || (Array.isArray(v) && v.length === 1 && !isObj(v[0]))) continue;
    if (i > last) out.push(text.slice(last, i));
    out.push(v);
    last = end + 1;
    i = end;
  }
  if (last < text.length) out.push(text.slice(last));
  return out;
}

/** The index of the bracket that closes the one at `start`, skipping strings; -1 when it never closes. */
function closing(s: string, start: number): number {
  let depth = 0;
  let str = false;
  for (let i = start; i < s.length; i++) {
    const c = s[i];
    if (str) {
      if (c === "\\") i++;
      else if (c === '"') str = false;
    } else if (c === '"') str = true;
    else if (c === "{" || c === "[") depth++;
    else if (c === "}" || c === "]") {
      depth--;
      if (depth === 0) return i;
    }
  }
  return -1;
}

/** A log message with the JSON in it as collapsed inspectors (`attrs`, when given, as one more). */
export function JsonText({ text, attrs, label }: { text: string; attrs?: unknown; label: string }) {
  const parts = useMemo(() => splitJson(text), [text]);
  return (
    <span className="min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">
      {parts.map((p, i) =>
        typeof p === "string" ? (
          // biome-ignore lint/suspicious/noArrayIndexKey: parts are positional
          <span key={i}>{p}</span>
        ) : (
          // biome-ignore lint/suspicious/noArrayIndexKey: parts are positional
          <JsonInspector key={i} value={p} label={label} framed={false} className="whitespace-normal" />
        ),
      )}
      {attrs !== undefined && attrs !== null && (
        <JsonInspector value={attrs} label={label} framed={false} className="whitespace-normal" />
      )}
    </span>
  );
}
