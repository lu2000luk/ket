// `/events/definitions` (08 §2.5, 02 §13): the project's event registry (events.list_definitions) on the house
// DataGrid: search (`?q=`), verified-only and hidden views as toolbar switches, 30-day volume and last seen; a row
// (or its name) opens the definition.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { useDeferredValue, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { EntityIcon } from "@/components/icons/entity-icon";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { type EventDefinition, useOffsetPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/definitions/")({
  component: Definitions,
});

function Definitions() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const [q0, setQ] = useUrlFilter("q");
  const [search, setSearch] = useState(q0 ?? "");
  const [verified, setVerified] = useState(false);
  const [hidden, setHidden] = useState(false);
  const s = useDeferredValue(search.trim());
  const q = useOffsetPages<{ definitions: EventDefinition[]; total?: number | null }>(
    "events.list_definitions",
    {
      project_id: project.id,
      limit: 200,
      ...(s ? { search: s } : {}),
      ...(verified ? { verified: true } : {}),
      ...(hidden ? { hidden: true } : {}),
    },
    (p) => p.definitions.length,
    { enabled: can(project, "events:read") },
  );
  if (!can(project, "events:read")) return <NoAccess />;
  const href = (d: EventDefinition) => `${base}/events/definitions/${encodeURIComponent(d.name)}`;
  const narrowed = !!s || verified || hidden;

  const columns: Column<EventDefinition>[] = [
    {
      id: "name",
      header: t("defs.name"),
      title: (d) => d.name,
      // room for the name beside up to three badges; narrower viewports scroll the table instead of eating the name
      className: "min-w-72",
      cell: (d) => (
        <span className="flex min-w-0 items-center gap-2">
          <EntityIcon icon={d.icon} kind="event" />
          <Link
            to={href(d) as "/"}
            className="min-w-[14ch] truncate rounded-sm font-mono text-mono hover:underline focus-visible:outline-2 focus-visible:outline-ring"
          >
            {d.name}
          </Link>
          {d.verified && <StatusBadge tone="success" label={t("defs.verified")} />}
          {d.builtin && <StatusBadge tone="neutral" label={t("defs.builtin")} />}
          {d.hidden && <StatusBadge tone="neutral" label={t("defs.hidden")} />}
        </span>
      ),
    },
    {
      id: "description",
      header: t("defs.description"),
      title: (d) => d.description ?? undefined,
      cell: (d) =>
        d.description ? (
          <span className="font-normal">{d.description}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "tags",
      header: t("defs.tags"),
      title: (d) => (d.tags ?? []).join(", ") || undefined,
      cell: (d) =>
        (d.tags ?? []).length ? (
          <span className="flex gap-1">
            {(d.tags ?? []).map((tag) => (
              <span key={tag} className="rounded-sm border px-1.5 text-micro">
                {tag}
              </span>
            ))}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "volume",
      header: t("defs.volume_events"),
      numeric: true,
      cell: (d) => formatNumber(d.volume_30d ?? 0),
    },
    { id: "last_seen", header: t("defs.last_seen"), cell: (d) => <Ago iso={d.last_seen} /> },
  ];

  return (
    <Page>
      <PageHeader title={t("defs.title")} />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="event-definitions"
          label={t("defs.title")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.definitions)}
          paging={q}
          rowKey={(d) => d.name}
          loading={q.isPending}
          onOpen={(d) => void navigate({ href: href(d) })}
          toolbar={
            <>
              <Input
                type="search"
                size="sm"
                aria-label={t("defs.search")}
                placeholder={t("defs.search")}
                className="max-w-xs"
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value);
                  setQ(e.target.value.trim() || undefined);
                }}
              />
              <Label className="flex items-center gap-2 font-normal text-body">
                <Switch checked={verified} onCheckedChange={setVerified} />
                {t("defs.verified_only")}
              </Label>
              <Label className="flex items-center gap-2 font-normal text-body">
                <Switch checked={hidden} onCheckedChange={setHidden} />
                {t("defs.hidden_only")}
              </Label>
            </>
          }
          empty={
            <EmptyState
              variant={narrowed ? "no-results" : "first-run"}
              title={narrowed ? t("defs.empty") : t("defs.none")}
              description={narrowed ? t("defs.empty_body") : t("defs.none_body")}
            />
          }
        />
      )}
    </Page>
  );
}
