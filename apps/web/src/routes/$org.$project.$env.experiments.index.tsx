// Experiments of this env (08 §2.5 `/experiments`, 05 §8): a status summary, URL-synced status chips and search,
// and the list with each experiment's flag rule, primary metric, run time and decision. New experiments start in
// the setup wizard; metrics have their own page.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Archive, Flag, FlaskConical, Plus } from "lucide-react";
import { useState } from "react";
import { ViewBand } from "@/components/dashboards/view-page";
import { type Column, DataGrid } from "@/components/data-grid";
import { ExperimentStatus } from "@/components/experiments/results";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { EntityIcon } from "@/components/icons/entity-icon";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import {
  daysBetween,
  EXPERIMENT_STATUSES,
  type Experiment,
  type Metric,
  type ExperimentStatus as Status,
} from "@/lib/experiments";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/experiments/")({
  validateSearch: (s: Record<string, unknown>): { status?: string } =>
    typeof s.status === "string" && EXPERIMENT_STATUSES.includes(s.status as Status)
      ? { status: s.status }
      : {},
  component: ExperimentsPage,
});

function ExperimentsPage() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [status] = useUrlFilter("status");
  const [search, setSearch] = useState("");
  const base = `/${org.slug}/${project.slug}/${env.slug}/experiments`;
  const flagsBase = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const canWrite = can(project, "experiments:write");
  const needle = useDebounced(search.trim(), 250);
  // archived experiments only under their own chip
  const input = {
    env_id: env.id,
    limit: 100,
    ...(status ? { status } : { archived: false }),
    ...(needle ? { q: needle } : {}),
  };
  const archive = useOpMutation("experiments.archive", {
    onSuccess: () => toast.success(t("exp.archived_done")),
    onError: (e) => toast.error(e),
  });
  const list = useOpPages<{
    experiments: Experiment[];
    next: string | null;
    total?: number | null;
  }>("experiments.list", input);
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const metricName = new Map((metrics.data?.metrics ?? []).map((m) => [m.id, m.name]));
  const rows = list.data?.pages.flatMap((p) => p.experiments) ?? [];
  const filtered = needle !== "" || !!status;

  const columns: Column<Experiment>[] = [
    {
      id: "experiment",
      header: t("exp.experiment"),
      className: "min-w-48",
      title: (e) => e.name,
      cell: (e) => (
        <Link
          to={`${base}/${encodeURIComponent(e.key)}` as "/"}
          className="flex min-w-0 items-center gap-2 outline-none hover:underline focus-visible:underline"
        >
          <EntityIcon icon={e.icon} kind="experiment" />
          <span className="flex min-w-0 flex-col">
            <span className="truncate font-medium">{e.name}</span>
            <span className="truncate text-mono text-muted-foreground">{e.key}</span>
          </span>
        </Link>
      ),
    },
    { id: "status", header: t("exp.status"), cell: (e) => <ExperimentStatus status={e.status} /> },
    {
      id: "flag",
      header: t("exp.flag"),
      title: (e) => e.flag_key ?? undefined,
      cell: (e) =>
        e.flag_key ? (
          <Link
            to={`${flagsBase}/${encodeURIComponent(e.flag_key)}` as "/"}
            onClick={(ev) => ev.stopPropagation()}
            className="truncate text-mono outline-none hover:underline focus-visible:underline"
          >
            {e.flag_key}
            <span className="text-muted-foreground"> · {e.rule_id}</span>
          </Link>
        ) : (
          "—"
        ),
    },
    {
      id: "metric",
      header: t("exp.primary"),
      title: (e) => metricName.get(e.primary_metric_id),
      cell: (e) => <span className="truncate">{metricName.get(e.primary_metric_id) ?? "—"}</span>,
    },
    {
      id: "days",
      header: t("exp.running_for"),
      numeric: true,
      unit: t("exp.days_unit"),
      cell: (e) => (e.started_at ? daysBetween(e.started_at, e.stopped_at) : "—"),
    },
    {
      id: "started",
      header: t("exp.started"),
      cell: (e) =>
        e.started_at ? (
          <time dateTime={e.started_at} title={formatDateTime(e.started_at)}>
            {formatAgo(e.started_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "decision",
      header: t("exp.decision"),
      cell: (e) =>
        e.decision?.variant ? (
          <span className="text-mono">{t("exp.shipped", { variant: e.decision.variant })}</span>
        ) : e.stop_reason === "guardrail" ? (
          <StatusBadge tone="error" label={t("exp.stopped_guardrail")} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("exp.title")}
        actions={
          <>
            <Button variant="ghost" render={<Link to={`${base}/metrics` as "/"} />}>
              {t("exp.metrics")}
            </Button>
            {canWrite && (
              <HideWhenEmpty>
                <Button render={<Link to={`${base}/new` as "/"} />}>
                  <Plus aria-hidden />
                  {t("exp.new")}
                </Button>
              </HideWhenEmpty>
            )}
          </>
        }
      />
      <ViewBand viewKey="experiments" label={t("views.band.experiments")} />
      <KpiStrip label={t("exp.summary")}>
        {(["running", "draft", "stopped", "concluded"] as const).map((s) => (
          <StatusCount
            key={s}
            envId={env.id}
            status={s}
            selected={status === s}
            onSelect={() =>
              void navigate({ to: ".", search: status === s ? {} : { status: s }, replace: true })
            }
          />
        ))}
      </KpiStrip>
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="experiments"
          label={t("exp.title")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(e) => e.id}
          loading={list.isPending}
          onOpen={(e) => void navigate({ href: `${base}/${encodeURIComponent(e.key)}` })}
          rowActions={(e) => [
            !!e.flag_key && {
              id: "flag",
              label: t("exp.open_flag"),
              icon: <Flag aria-hidden />,
              href: `${flagsBase}/${encodeURIComponent(e.flag_key)}`,
            },
            canWrite &&
              e.status !== "running" &&
              e.status !== "archived" && {
                id: "archive",
                label: t("exp.archive"),
                icon: <Archive aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("exp.archive_title", { name: e.name }),
                  description: t("exp.archive_body"),
                },
                onSelect: () => archive.mutateAsync({ env_id: env.id, id: e.key }),
              },
          ]}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "status",
                  label: t("exp.status"),
                  options: EXPERIMENT_STATUSES.map((s) => ({
                    value: s,
                    label: t(`exp.status_${s}` as MessageKey),
                  })),
                },
              ]}
            >
              <Input
                type="search"
                size="sm"
                aria-label={t("exp.search")}
                placeholder={t("exp.search")}
                className="w-56 max-w-full"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </FilterBar>
          }
          empty={
            <EmptyState
              firstRun
              variant={filtered ? "no-results" : "first-run"}
              icon={filtered ? undefined : <FlaskConical aria-hidden />}
              title={filtered ? t("exp.none_match") : t("exp.none")}
              description={filtered ? t("exp.none_match_body") : t("exp.none_body")}
              action={
                !filtered && canWrite ? (
                  <Button variant="outline" render={<Link to={`${base}/new` as "/"} />}>
                    <Plus aria-hidden />
                    {t("exp.new")}
                  </Button>
                ) : undefined
              }
            />
          }
          paging={list}
        />
      )}
    </Page>
  );
}

/** A summary card: the count of one status over every page (the list Op's `total`), whatever the chips filter. */
function StatusCount({
  envId,
  status,
  selected,
  onSelect,
}: {
  envId: string;
  status: Status;
  selected: boolean;
  onSelect: () => void;
}) {
  const q = useOpQuery<{ total?: number | null }>("experiments.list", {
    env_id: envId,
    status,
    limit: 1,
  });
  return (
    <KpiCard
      compare={false}
      label={t(`exp.status_${status}` as MessageKey)}
      value={q.isError ? null : (q.data?.total ?? undefined)}
      loading={q.isPending}
      error={q.isError}
      selected={selected}
      onSelect={onSelect}
    />
  );
}
