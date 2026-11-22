// Event rows (events.list, users.timeline, events.tail): time, name, user, context and chosen property columns;
// a row expands to its full properties.
import { Link } from "@tanstack/react-router";
import { ChevronDown, ChevronRight } from "lucide-react";
import { Fragment, useState } from "react";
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
}: {
  rows: EventRow[];
  label: string;
  /** `/:org/:project/:env` for user links */
  base: string;
  columns?: ContextColumn[];
  /** property keys shown as columns */
  props?: string[];
  showUser?: boolean;
}) {
  const [open, setOpen] = useState<string | null>(null);
  const span = 4 + (showUser ? 1 : 0) + columns.length + props.length;
  return (
    <Table aria-label={label}>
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
        {rows.map((e) => {
          const expanded = open === e.uuid;
          return (
            <Fragment key={e.uuid}>
              <TableRow>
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
                  <TableCell className="max-w-48 truncate font-mono">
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
                  <TableCell key={c} className="max-w-48 truncate">
                    {showValue((e as unknown as Record<string, unknown>)[c])}
                  </TableCell>
                ))}
                {props.map((p) => (
                  <TableCell key={p} className="max-w-48 truncate font-mono">
                    {showValue(e.properties?.[p])}
                  </TableCell>
                ))}
                <TableCell className="max-w-64 truncate text-muted-foreground">
                  {context(e)}
                </TableCell>
              </TableRow>
              {expanded && (
                <TableRow>
                  <TableCell colSpan={span}>
                    <JsonView value={e} label={t("events.details_of", { event: e.event })} />
                  </TableCell>
                </TableRow>
              )}
            </Fragment>
          );
        })}
      </TableBody>
    </Table>
  );
}
