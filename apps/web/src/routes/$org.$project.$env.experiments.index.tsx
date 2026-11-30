// Experiments of this env (08 §2.5 `/experiments`, 05 §8): a status summary, URL-synced status chips and search,
// and the list with each experiment's flag rule, primary metric, run time and decision. New experiments start in
// the setup wizard; metrics have their own page.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { FlaskConical, Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { ExperimentStatus } from "@/components/experiments/results";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useApi, useOpQuery } from "@/lib/api";
import {
  daysBetween,
  EXPERIMENT_STATUSES,
  type Experiment,
  type Metric,
  type ExperimentStatus as Status,
} from "@/lib/experiments";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/experiments/")({
  validateSearch: (s: Record<string, unknown>): { status?: string } =>
    typeof s.status === "string" && EXPERIMENT_STATUSES.includes(s.status as Status)
      ? { status: s.status }
      : {},
  component: ExperimentsPage,
});

function ExperimentsPage() {
  const { org, project, env } = Route.useRouteContext();
  const api = useApi();
  const navigate = useNavigate();
  const [status] = useUrlFilter("status");
  const [search, setSearch] = useState("");
  const base = `/${org.slug}/${project.slug}/${env.slug}/experiments`;
  const flagsBase = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const canWrite = can(project, "experiments:write");
  const input = { env_id: env.id, limit: 100, ...(status ? { status } : {}) };

  const list = useInfiniteQuery({
    queryKey: ["experiments.list", input, "pages"],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ experiments: Experiment[]; next: string | null }>(
        "experiments.list",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  // the summary counts every status, whatever the chip filters
  const all = useOpQuery<{ experiments: Experiment[] }>("experiments.list", {
    env_id: env.id,
    limit: 200,
  });
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const metricName = new Map((metrics.data?.metrics ?? []).map((m) => [m.id, m.name]));
  const count = (s: Status) =>
    all.data ? all.data.experiments.filter((e) => e.status === s).length : undefined;

  const needle = search.trim().toLowerCase();
  const rows = (list.data?.pages.flatMap((p) => p.experiments) ?? []).filter(
    (e) =>
      (status || e.status !== "archived") &&
      (needle === "" ||
        e.key.includes(needle) ||
        e.name.toLowerCase().includes(needle) ||
        (e.flag_key ?? "").includes(needle)),
  );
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
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium">{e.name}</span>
          <span className="truncate text-mono text-muted-foreground">{e.key}</span>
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
      <KpiStrip label={t("exp.summary")}>
        {(["running", "draft", "stopped", "concluded"] as const).map((s) => (
          <KpiCard
            key={s}
            compare={false}
            label={t(`exp.status_${s}` as MessageKey)}
            value={all.isError ? null : count(s)}
            loading={all.isPending}
            error={all.isError}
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
          footer={
            list.hasNextPage && (
              <Button
                variant="outline"
                size="sm"
                loading={list.isFetchingNextPage}
                onClick={() => list.fetchNextPage()}
              >
                {t("flags.load_more")}
              </Button>
            )
          }
        />
      )}
    </Page>
  );
}
