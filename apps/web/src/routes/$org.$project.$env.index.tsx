// Env overview (08 §2.5 "/"): what the shell can show from today's Ops (events.volume); crash-free %, AI spend,
// flag changes, deploys and the onboarding checklist join with their pages (#99–#104, tracks D/E).
import { createFileRoute } from "@tanstack/react-router";
import { NoAccess, QueryError } from "@/components/states";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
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
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/")({ component: Overview });

interface VolumeRow {
  event: string;
  count: number;
  users: number;
}

function Overview() {
  const { project, env } = Route.useRouteContext();
  return (
    <div className="flex flex-col gap-6 p-6">
      <header className="min-w-0">
        <h1 className="break-words font-semibold text-2xl">
          {t("overview.title", { env: env.name })}
        </h1>
        <p className="truncate text-muted-foreground text-sm">{project.name}</p>
      </header>
      {can(project, "events:read") ? <EventVolume envId={env.id} /> : <NoAccess />}
    </div>
  );
}

function EventVolume({ envId }: { envId: string }) {
  // live analytics: never stale (08 §2.6). The op's max limit, so the headline total is not just the top 10.
  const q = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    { env_id: envId, interval: "total", limit: 10_000 },
    { staleTime: 0 },
  );
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const all = q.data?.rows ?? [];
  const total = all.reduce((a, r) => a + r.count, 0);
  const rows = all.slice(0, 10);
  return (
    <div className="grid gap-4 md:grid-cols-3">
      <Card>
        <CardHeader>
          <CardDescription>{t("overview.events_7d")}</CardDescription>
          <CardTitle className="text-3xl tabular-nums">
            {q.isPending ? <Skeleton className="h-9 w-24" /> : formatNumber(total)}
          </CardTitle>
        </CardHeader>
      </Card>
      <Card className="min-w-0 md:col-span-2">
        <CardHeader>
          <CardTitle>{t("overview.top_events")}</CardTitle>
          <CardDescription>{t("overview.top_events_body")}</CardDescription>
        </CardHeader>
        <CardPanel>
          {q.isPending ? (
            <Skeleton className="h-32 w-full" />
          ) : rows.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("overview.no_events")}</p>
          ) : (
            <Table aria-label={t("overview.top_events")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("overview.event")}</TableHead>
                  <TableHead className="text-end">{t("overview.count")}</TableHead>
                  <TableHead className="text-end">{t("overview.users")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {rows.map((r) => (
                  <TableRow key={r.event}>
                    <TableCell className="max-w-64 truncate font-mono" title={r.event}>
                      {r.event}
                    </TableCell>
                    <TableCell className="text-end tabular-nums">{formatNumber(r.count)}</TableCell>
                    <TableCell className="text-end tabular-nums">{formatNumber(r.users)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </CardPanel>
      </Card>
    </div>
  );
}
