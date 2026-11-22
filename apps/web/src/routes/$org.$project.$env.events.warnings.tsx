// `/events/warnings` (02 §5.3, §13): what ingestion warned about (ingest.list_warnings): code, event, SDK, count,
// first/last seen and the latest sample, over a time window, filterable by code, event and SDK.
import { createFileRoute } from "@tanstack/react-router";
import { ChevronDown, ChevronRight } from "lucide-react";
import { Fragment, useDeferredValue, useMemo, useState } from "react";
import { Choice, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardPanel } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/warnings")({
  component: Warnings,
});

interface Warning {
  code: string;
  event: string;
  count: number;
  libs: string[];
  first_seen: string;
  last_seen: string;
  sample: string;
}

const SPANS = { "1h": 3_600_000, "24h": 86_400_000, "7d": 7 * 86_400_000, "30d": 30 * 86_400_000 };

function Warnings() {
  const { project, env } = Route.useRouteContext();
  const [span, setSpan] = useState<keyof typeof SPANS>("24h");
  const [event, setEvent] = useState("");
  const [lib, setLib] = useState("");
  const [code, setCode] = useState("");
  const [open, setOpen] = useState<string | null>(null);
  const from = useMemo(() => new Date(Date.now() - SPANS[span]).toISOString(), [span]);
  const ev = useDeferredValue(event.trim());
  const lb = useDeferredValue(lib.trim());
  const cd = useDeferredValue(code.trim());
  const q = useOpQuery<{ warnings: Warning[] }>(
    "ingest.list_warnings",
    {
      env_id: env.id,
      from,
      limit: 1000,
      ...(ev ? { event: ev } : {}),
      ...(lb ? { lib: lb } : {}),
      ...(cd ? { code: cd.split(",").map((s) => s.trim()) } : {}),
    },
    { enabled: can(project, "events:read"), staleTime: 0 },
  );
  if (!can(project, "events:read")) return <NoAccess />;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("warnings.title")} description={t("warnings.body")} />
      <Card>
        <CardPanel className="flex flex-wrap items-end gap-4">
          <Choice
            label={t("explore.window")}
            value={span}
            onChange={(v) => setSpan(v as keyof typeof SPANS)}
            options={Object.keys(SPANS).map((w) => ({
              value: w,
              label: t(`explore.window_${w}` as MessageKey),
            }))}
          />
          <Field className="w-56">
            <FieldLabel>{t("warnings.code")}</FieldLabel>
            <Input
              value={code}
              onChange={(e) => setCode(e.target.value)}
              placeholder="old_timestamp"
            />
          </Field>
          <Field className="w-56">
            <FieldLabel>{t("events.event")}</FieldLabel>
            <Input value={event} onChange={(e) => setEvent(e.target.value)} />
          </Field>
          <Field className="w-56">
            <FieldLabel>{t("warnings.lib")}</FieldLabel>
            <Input value={lib} onChange={(e) => setLib(e.target.value)} placeholder="ket-js" />
          </Field>
        </CardPanel>
      </Card>
      {q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.data.warnings.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("warnings.empty")}</p>
      ) : (
        <Table aria-label={t("warnings.title")}>
          <TableHeader>
            <TableRow>
              <TableHead className="w-8">
                <span className="sr-only">{t("events.details")}</span>
              </TableHead>
              <TableHead>{t("warnings.code")}</TableHead>
              <TableHead>{t("events.event")}</TableHead>
              <TableHead className="text-end">{t("user.count")}</TableHead>
              <TableHead>{t("warnings.lib")}</TableHead>
              <TableHead>{t("users.last_seen")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {q.data.warnings.map((w) => {
              const id = `${w.code}:${w.event}`;
              return (
                <Fragment key={id}>
                  <TableRow>
                    <TableCell>
                      <Button
                        size="icon-xs"
                        variant="ghost"
                        disabled={!w.sample}
                        aria-expanded={open === id}
                        aria-label={t("warnings.sample_of", { code: w.code })}
                        onClick={() => setOpen(open === id ? null : id)}
                      >
                        {open === id ? <ChevronDown aria-hidden /> : <ChevronRight aria-hidden />}
                      </Button>
                    </TableCell>
                    <TableCell>
                      <Badge variant="warning">{w.code}</Badge>
                    </TableCell>
                    <TableCell className="font-mono">{w.event || "—"}</TableCell>
                    <TableCell className="text-end tabular-nums">{formatNumber(w.count)}</TableCell>
                    <TableCell>{w.libs.join(", ") || "—"}</TableCell>
                    <TableCell>{formatDateTime(w.last_seen)}</TableCell>
                  </TableRow>
                  {open === id && (
                    <TableRow>
                      <TableCell colSpan={6}>
                        <pre className="max-h-64 overflow-auto rounded-md border bg-muted p-3 font-mono text-xs">
                          {w.sample}
                        </pre>
                      </TableCell>
                    </TableRow>
                  )}
                </Fragment>
              );
            })}
          </TableBody>
        </Table>
      )}
    </div>
  );
}
