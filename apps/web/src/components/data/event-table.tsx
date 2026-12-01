// Event rows (events.list, users.timeline, events.tail) in the house table style (DESIGN.md "Tables"): sticky
// header, 36 px rows (the grid density), the event name first, the user, chosen context and property columns, a
// muted context summary and a relative time (absolute on hover). A row click, Enter or its details button opens the
// event in a right-hand drawer (facts, properties, raw JSON, "open in scratchpad"); j/k and arrows move between
// rows. `virtual` (the live tail's 10k-row buffer, 08 §2.3 UP12) renders only the rows in view through
// `@tanstack/react-virtual` (fixed 36 px rows, spacer rows).
import { Link, useRouteContext } from "@tanstack/react-router";
import { useVirtualizer } from "@tanstack/react-virtual";
import { PanelRightOpen } from "lucide-react";
import { type KeyboardEvent, type ReactNode, useRef, useState } from "react";
import { Facts } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { PlatformsInline } from "@/components/users/platforms";
import { useOpQuery } from "@/lib/api";
import { type EventRow, showValue, type UserProfile } from "@/lib/data";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { parseUa, UA_KEYS } from "@/lib/ua";
import { cn } from "@/lib/utils";
import { CountryValue, JsonView, PropList } from "./parts";

export const CONTEXT_COLUMNS = [
  "os",
  "browser",
  "device_type",
  "country",
  "city",
  "pathname",
  "screen_name",
  "app_version",
  "lib",
  "distinct_id",
  "session_id",
] as const;
export type ContextColumn = (typeof CONTEXT_COLUMNS)[number];

const ROW_PX = 36;
// below this a plain table is cheaper than measuring, and keeps every row in the DOM for find-in-page
const VIRTUAL_MIN = 200;

function context(e: EventRow): string {
  return [e.os, e.browser, e.country, e.pathname ?? e.screen_name].filter(Boolean).join(" · ");
}

const TH =
  "sticky top-0 z-10 h-8 whitespace-nowrap border-b bg-muted px-3 text-start font-medium text-micro text-muted-foreground";
const TD = "h-(--row-h) max-w-56 truncate px-3";

export function EventTable({
  rows,
  label,
  base,
  columns = [],
  props = [],
  showUser = true,
  virtual = false,
  maxHeight = "70vh",
}: {
  rows: EventRow[];
  label: string;
  /** `/:org/:project/:env` for user links */
  base: string;
  columns?: ContextColumn[];
  /** property keys shown as columns */
  props?: string[];
  showUser?: boolean;
  /** window the rows (large, fast-growing lists) */
  virtual?: boolean;
  /** the scroll area's height when `virtual` (the header sticks inside it) */
  maxHeight?: string;
}) {
  const [open, setOpen] = useState<EventRow | null>(null);
  const span = 4 + (showUser ? 1 : 0) + columns.length + props.length;
  const scroller = useRef<HTMLDivElement>(null);
  const windowed = virtual && rows.length > VIRTUAL_MIN;
  const v = useVirtualizer({
    count: windowed ? rows.length : 0,
    getScrollElement: () => scroller.current,
    estimateSize: () => ROW_PX,
    overscan: 10,
    getItemKey: (i) => rows[i]?.uuid ?? i,
  });
  const items = windowed ? v.getVirtualItems() : null;
  const visible = items ? items.map((it) => rows[it.index]) : rows;
  const padTop = items?.[0]?.start ?? 0;
  const padBottom = items?.length ? v.getTotalSize() - (items[items.length - 1]?.end ?? 0) : 0;

  const onKey = (e: KeyboardEvent<HTMLTableSectionElement>) => {
    const row = e.target;
    if (!(row instanceof HTMLTableRowElement)) return;
    const step =
      e.key === "j" || e.key === "ArrowDown" ? 1 : e.key === "k" || e.key === "ArrowUp" ? -1 : 0;
    if (!step) return;
    e.preventDefault();
    let next = step > 0 ? row.nextElementSibling : row.previousElementSibling;
    while (next && !(next as HTMLElement).dataset.row)
      next = step > 0 ? next.nextElementSibling : next.previousElementSibling;
    (next as HTMLElement | null)?.focus();
  };

  return (
    <>
      <div
        ref={scroller}
        className="min-w-0 overflow-auto overscroll-contain rounded-xl border bg-card"
        style={virtual ? { maxHeight } : undefined}
      >
        <table
          aria-label={label}
          aria-rowcount={windowed ? rows.length + 1 : undefined}
          className="w-full border-collapse text-body"
        >
          <thead>
            <tr>
              <th scope="col" className={TH}>
                {t("events.event")}
              </th>
              {showUser && (
                <th scope="col" className={TH}>
                  {t("events.user")}
                </th>
              )}
              {columns.map((c) => (
                <th key={c} scope="col" className={TH}>
                  {t(`events.col_${c}` as MessageKey)}
                </th>
              ))}
              {props.map((p) => (
                <th key={p} scope="col" className={cn(TH, "font-mono")}>
                  {p}
                </th>
              ))}
              {/* context hides on narrow screens so Time and the details button stay in view (drawer has it) */}
              <th scope="col" className={cn(TH, "hidden lg:table-cell")}>
                {t("events.context")}
              </th>
              <th scope="col" className={cn(TH, "text-end")}>
                {t("events.time")}
              </th>
              <th scope="col" className={cn(TH, "w-10 px-1")}>
                <span className="sr-only">{t("events.details")}</span>
              </th>
            </tr>
          </thead>
          <tbody onKeyDown={onKey}>
            {padTop > 0 && (
              <tr aria-hidden style={{ height: padTop }}>
                <td colSpan={span} />
              </tr>
            )}
            {visible.map((e, i) => (
              <tr
                key={e.uuid}
                data-row
                tabIndex={i === 0 ? 0 : -1}
                style={windowed ? { height: ROW_PX } : undefined}
                onClick={(ev) => {
                  if ((ev.target as HTMLElement).closest("a, button")) return;
                  setOpen(e);
                }}
                onKeyDown={(ev) => {
                  if (ev.key === "Enter" && ev.target === ev.currentTarget) {
                    ev.preventDefault();
                    setOpen(e);
                  }
                }}
                className="cursor-pointer border-b outline-none last:border-0 hover:bg-muted focus-visible:bg-muted focus-visible:shadow-[inset_2px_0_0_var(--color-brand)]"
              >
                <td className={cn(TD, "w-full min-w-40 max-w-0 font-medium")} title={e.event}>
                  <span className="flex min-w-0 items-center gap-2">
                    <span className="truncate font-mono text-mono">{e.event}</span>
                    {e.is_bot && <StatusBadge tone="warning" label={t("events.bot")} />}
                  </span>
                </td>
                {showUser && (
                  <td className={cn(TD, "font-mono text-mono")} title={e.distinct_id || e.user_id}>
                    {e.user_id ? (
                      <Link
                        to={`${base}/users/${encodeURIComponent(e.user_id)}` as "/"}
                        className="rounded-sm hover:underline focus-visible:outline-2 focus-visible:outline-ring"
                      >
                        {e.distinct_id || e.user_id}
                      </Link>
                    ) : (
                      e.distinct_id || "—"
                    )}
                  </td>
                )}
                {columns.map((c) => {
                  const val = showValue((e as unknown as Record<string, unknown>)[c]);
                  return (
                    <td key={c} className={TD} title={val}>
                      {val || "—"}
                    </td>
                  );
                })}
                {props.map((p) => (
                  <td
                    key={p}
                    className={cn(TD, "font-mono text-mono")}
                    title={showValue(e.properties?.[p])}
                  >
                    {showValue(e.properties?.[p]) || "—"}
                  </td>
                ))}
                <td
                  className={cn(TD, "hidden max-w-48 text-muted-foreground lg:table-cell")}
                  title={context(e)}
                >
                  {context(e) || "—"}
                </td>
                <td className="h-(--row-h) whitespace-nowrap px-3 text-end text-muted-foreground">
                  <Ago iso={e.ts} />
                </td>
                <td className="h-(--row-h) px-1 text-end">
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-haspopup="dialog"
                    aria-label={t("events.toggle", { event: e.event, time: formatDateTime(e.ts) })}
                    onClick={() => setOpen(e)}
                  >
                    <PanelRightOpen aria-hidden />
                  </Button>
                </td>
              </tr>
            ))}
            {padBottom > 0 && (
              <tr aria-hidden style={{ height: padBottom }}>
                <td colSpan={span} />
              </tr>
            )}
          </tbody>
        </table>
      </div>
      <EventSheet event={open} base={base} onClose={() => setOpen(null)} />
    </>
  );
}

/** One event in the right-hand drawer: facts, properties, the raw JSON and scratchpad links. */
export function EventSheet({
  event: e,
  base,
  onClose,
}: {
  event: EventRow | null;
  base: string;
  onClose: () => void;
}) {
  // the event's user's platforms (users.get, cached with the user page's)
  const envId = (useRouteContext({ strict: false }) as { env?: { id: string } }).env?.id;
  const owner = useOpQuery<UserProfile>(
    "users.get",
    { env_id: envId, user_id: e?.user_id },
    { enabled: !!envId && !!e?.user_id, retry: false },
  );
  // no id check: users.get answers a merged-away id with the canonical user, and the query key follows `user_id`
  const os = e?.user_id ? owner.data?.os : null;
  return (
    <Sheet open={!!e} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" className="[--sheet-w:32rem]">
        {e && (
          <>
            <SheetHeader>
              <SheetTitle className="font-mono">{e.event}</SheetTitle>
              <SheetDescription>
                {formatDateTime(e.ts)} · <Ago iso={e.ts} />
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              <Facts
                label={t("events.facts")}
                items={[
                  [
                    t("events.user"),
                    e.user_id ? (
                      <Link
                        key="user"
                        to={`${base}/users/${encodeURIComponent(e.user_id)}` as "/"}
                        className="font-mono text-mono hover:underline"
                        onClick={onClose}
                      >
                        {e.distinct_id || e.user_id}
                      </Link>
                    ) : (
                      e.distinct_id
                    ),
                  ],
                  ...(os?.length
                    ? [
                        [t("events.user_os"), <PlatformsInline key="os" os={os} max={3} />] as [
                          string,
                          ReactNode,
                        ],
                      ]
                    : []),
                  [t("events.col_session_id"), mono(e.session_id)],
                  ...contextFacts(e),
                ]}
              />
              <section className="flex flex-col gap-2">
                <h3 className="text-section">{t("user.properties")}</h3>
                <PropList props={e.properties ?? {}} label={t("user.properties")} />
              </section>
              <section className="flex flex-col gap-2">
                <h3 className="text-section">{t("events.raw")}</h3>
                <JsonView value={e} label={t("events.details_of", { event: e.event })} />
              </section>
            </SheetBody>
            <SheetFooter className="justify-start">
              <OpenInScratchpad
                kind="event"
                id={e.uuid}
                size="sm"
                label={t("scratch.open_event_in")}
              />
              {e.session_id && (
                <OpenInScratchpad
                  kind="session"
                  id={String(e.session_id)}
                  size="sm"
                  label={t("scratch.open_session_in")}
                />
              )}
            </SheetFooter>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

const join = (...parts: (string | null | undefined)[]) => parts.filter(Boolean).join(" ") || null;

/**
 * The device, location and page facts of an event, from its stored columns, else from what its properties hold
 * (a raw user agent parsed for display, `$geo_country`, `$lib`, ...); empty facts are left out.
 */
function contextFacts(e: EventRow): [string, ReactNode][] {
  const p = e.properties ?? {};
  const str = (k: string) => (typeof p[k] === "string" ? (p[k] as string) : null);
  const rawUa = [...UA_KEYS].map(str).find(Boolean);
  const ua = !e.os && !e.browser && rawUa ? parseUa(rawUa) : {};
  const country = e.country ?? str("$geo_country") ?? str("$country");
  const rows: [string, ReactNode][] = [
    [t("events.col_os"), join(e.os ?? ua.os, e.os_version ?? ua.osVersion)],
    [
      t("events.col_browser"),
      join(e.browser ?? ua.browser, e.browser_version ?? ua.browserVersion),
    ],
    [
      t("events.col_device_type"),
      join(
        e.device_type ?? ua.type,
        (e.device_model ?? ua.device) && `· ${e.device_model ?? ua.device}`,
      ),
    ],
    [
      t("events.col_country"),
      country ? <CountryValue key="c" code={country} city={e.city} /> : null,
    ],
    [t("events.col_pathname"), mono(e.pathname ?? e.screen_name ?? str("$pathname"))],
    [t("events.col_app_version"), e.app_version ?? str("$app_version")],
    [t("events.col_lib"), e.lib ?? str("$lib") ?? str("lib")],
  ];
  return rows.filter(([, v]) => v != null && v !== "");
}

const mono = (v: string | null | undefined) =>
  v ? <span className="break-all font-mono text-mono">{v}</span> : null;
