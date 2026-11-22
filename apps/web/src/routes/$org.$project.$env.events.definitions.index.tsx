// `/events/definitions` (08 §2.5, 02 §13): the project's event registry (events.list_definitions): search,
// verified-only and hidden views, 30-day volume and last seen; each name opens its definition.
import { createFileRoute, Link } from "@tanstack/react-router";
import { useDeferredValue, useState } from "react";
import { PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Card, CardPanel } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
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
import type { EventDefinition } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/definitions/")({
  component: Definitions,
});

function Definitions() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const [search, setSearch] = useState("");
  const [verified, setVerified] = useState(false);
  const [hidden, setHidden] = useState(false);
  const s = useDeferredValue(search.trim());
  const q = useOpQuery<{ definitions: EventDefinition[] }>(
    "events.list_definitions",
    {
      project_id: project.id,
      limit: 1000,
      ...(s ? { search: s } : {}),
      ...(verified ? { verified: true } : {}),
      ...(hidden ? { hidden: true } : {}),
    },
    { enabled: can(project, "events:read") },
  );
  if (!can(project, "events:read")) return <NoAccess />;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("defs.title")} description={t("defs.body")} />
      <Card>
        <CardPanel className="flex flex-wrap items-end gap-4">
          <Field className="w-72">
            <FieldLabel>{t("defs.search")}</FieldLabel>
            <Input type="search" value={search} onChange={(e) => setSearch(e.target.value)} />
          </Field>
          <Label className="flex cursor-pointer items-center font-normal gap-2 pb-2 text-sm">
            <Checkbox
              checked={verified}
              onCheckedChange={(v) => setVerified(!!v)}
              aria-label={t("defs.verified_only")}
            />
            {t("defs.verified_only")}
          </Label>
          <Label className="flex cursor-pointer items-center font-normal gap-2 pb-2 text-sm">
            <Checkbox
              checked={hidden}
              onCheckedChange={(v) => setHidden(!!v)}
              aria-label={t("defs.hidden_only")}
            />
            {t("defs.hidden_only")}
          </Label>
        </CardPanel>
      </Card>
      {q.isPending ? (
        <Skeleton className="h-64 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.data.definitions.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("defs.empty")}</p>
      ) : (
        <Table aria-label={t("defs.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("defs.name")}</TableHead>
              <TableHead>{t("defs.description")}</TableHead>
              <TableHead>{t("defs.tags")}</TableHead>
              <TableHead className="text-end">{t("defs.volume")}</TableHead>
              <TableHead>{t("defs.last_seen")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {q.data.definitions.map((d) => (
              <TableRow key={d.name}>
                <TableCell className="font-mono">
                  <Link to={`${base}/events/definitions/${encodeURIComponent(d.name)}` as "/"}>
                    {d.name}
                  </Link>
                  {d.verified && (
                    <Badge variant="success" className="ms-2">
                      {t("defs.verified")}
                    </Badge>
                  )}
                  {d.builtin && (
                    <Badge variant="outline" className="ms-2">
                      {t("defs.builtin")}
                    </Badge>
                  )}
                  {d.hidden && (
                    <Badge variant="secondary" className="ms-2">
                      {t("defs.hidden")}
                    </Badge>
                  )}
                </TableCell>
                <TableCell className="max-w-96 truncate" title={d.description ?? undefined}>
                  {d.description ?? "—"}
                </TableCell>
                <TableCell>
                  <div className="flex flex-wrap gap-1">
                    {(d.tags ?? []).map((tag) => (
                      <Badge key={tag} variant="outline">
                        {tag}
                      </Badge>
                    ))}
                  </div>
                </TableCell>
                <TableCell className="text-end tabular-nums">
                  {formatNumber(d.volume_30d ?? 0)}
                </TableCell>
                <TableCell>{d.last_seen ? formatDateTime(d.last_seen) : "—"}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
    </div>
  );
}
