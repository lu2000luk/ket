// Event rows (events.list, users.timeline, events.tail): time, name, user, context and chosen property columns;
// a row expands to its full properties. `virtual` (the live tail's 10k-row buffer, 08 §2.3 UP12) renders only the
// rows in view through `@tanstack/react-virtual` (fixed 36 px rows, spacer rows) and shows the expanded row below.
import { Link } from "@tanstack/react-router";
import { useVirtualizer } from "@tanstack/react-virtual";
import { ChevronDown, ChevronRight } from "lucide-react";
import { Fragment, useRef, useState } from "react";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { type EventRow, showValue } from "@/lib/data";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { JsonView } from "./parts";

/** "Open in scratchpad" for an expanded event (and its session), 08 §13. */
function EventScratch({ e }: { e: EventRow }) {
  return (
    <div className="mb-2 flex flex-wrap gap-2">
      <OpenInScratchpad kind="event" id={e.uuid} size="xs" label={t("scratch.open_event_in")} />
      {e.session_id && (
        <OpenInScratchpad
          kind="session"
          id={String(e.session_id)}
          size="xs"
          label={t("scratch.open_session_in")}
        />
      )}
    </div>
  );
}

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

export function EventTable({
  rows,
  label,
  base,
  columns = [],
  props = [],
  showUser = true,
  virtual = false,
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
}) {
  const [open, setOpen] = useState<string | null>(null);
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
  const openRow = windowed && open ? rows.find((e) => e.uuid === open) : undefined;

  const table = (
    <Table aria-label={label} aria-rowcount={windowed ? rows.length + 1 : undefined}>
      <TableHeader>
        <TableRow>
          <TableHead className="w-8">
            <span className="sr-only">{t("events.details")}</span>
          </TableHead>
          <TableHead>{t("events.time")}</TableHead>
          <TableHead>{t("events.event")}</TableHead>
          {showUser && <TableHead>{t("events.user")}</TableHead>}
          {columns.map((c) => (
            <TableHead key={c}>{t(`events.col_${c}` as MessageKey)}</TableHead>
          ))}
          {props.map((p) => (
            <TableHead key={p} className="font-mono">
              {p}
            </TableHead>
          ))}
          <TableHead>{t("events.context")}</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {padTop > 0 && (
          <tr aria-hidden style={{ height: padTop }}>
            <td colSpan={span} />
          </tr>
        )}
        {visible.map((e) => {
          const expanded = open === e.uuid;
          return (
            <Fragment key={e.uuid}>
              <TableRow style={windowed ? { height: ROW_PX } : undefined}>
                <TableCell>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-expanded={expanded}
                    aria-label={t("events.toggle", { event: e.event, time: formatDateTime(e.ts) })}
                    onClick={() => setOpen(expanded ? null : e.uuid)}
                  >
                    {expanded ? <ChevronDown aria-hidden /> : <ChevronRight aria-hidden />}
                  </Button>
                </TableCell>
                <TableCell className="whitespace-nowrap tabular-nums">
                  {formatDateTime(e.ts)}
                </TableCell>
                <TableCell className="font-mono">
                  {e.event}
                  {e.is_bot && (
                    <Badge variant="warning" className="ms-2">
                      {t("events.bot")}
                    </Badge>
                  )}
                </TableCell>
                {showUser && (
                  <TableCell
                    className="max-w-48 truncate font-mono"
                    title={e.distinct_id || e.user_id}
                  >
                    {e.user_id ? (
                      <Link to={`${base}/users/${encodeURIComponent(e.user_id)}` as "/"}>
                        {e.distinct_id || e.user_id}
                      </Link>
                    ) : (
                      e.distinct_id
                    )}
                  </TableCell>
                )}
                {columns.map((c) => (
                  <TableCell
                    key={c}
                    className="max-w-48 truncate"
                    title={showValue((e as unknown as Record<string, unknown>)[c])}
                  >
                    {showValue((e as unknown as Record<string, unknown>)[c])}
                  </TableCell>
                ))}
                {props.map((p) => (
                  <TableCell
                    key={p}
                    className="max-w-48 truncate font-mono"
                    title={showValue(e.properties?.[p])}
                  >
                    {showValue(e.properties?.[p])}
                  </TableCell>
                ))}
                <TableCell className="max-w-64 truncate text-muted-foreground" title={context(e)}>
                  {context(e)}
                </TableCell>
              </TableRow>
              {expanded && !windowed && (
                <TableRow>
                  <TableCell colSpan={span}>
                    <EventScratch e={e} />
                    <JsonView value={e} label={t("events.details_of", { event: e.event })} />
                  </TableCell>
                </TableRow>
              )}
            </Fragment>
          );
        })}
        {padBottom > 0 && (
          <tr aria-hidden style={{ height: padBottom }}>
            <td colSpan={span} />
          </tr>
        )}
      </TableBody>
    </Table>
  );

  if (!virtual) return table;
  return (
    <div className="flex flex-col gap-3">
      <div ref={scroller} className="max-h-[70vh] overflow-y-auto overscroll-contain">
        {table}
      </div>
      {openRow && (
        <div>
          <EventScratch e={openRow} />
          <JsonView value={openRow} label={t("events.details_of", { event: openRow.event })} />
        </div>
      )}
    </div>
  );
}
