// Where the flag is used: exposures in this env (`flags.exposures`) as KPIs and a chart, code references uploaded by
// `ket flags scan` (`flags.code_refs`, 05 §7.2) and how app code reads it.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Choice } from "@/components/flags/choice";
import { columns, ExposureChart, type ExposureRow } from "@/components/flags/exposure-chart";
import { useFlag } from "@/components/flags/use-flag";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel, Section } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useApi, useOpQuery } from "@/lib/api";
import { type EnvFlag, sdkSnippet } from "@/lib/flags";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/usage")({
  component: Usage,
});

interface CodeRef {
  repo: string;
  branch: string;
  path: string;
  line: number;
  commit_sha: string;
  uploaded_at: string;
}

const RANGES = ["7", "30", "90"] as const;

function Usage() {
  const { project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  const api = useApi();
  const [days, setDays] = useState<(typeof RANGES)[number]>("30");

  // live analytics: never stale (08 §2.6)
  const exposures = useOpQuery<{ series: ExposureRow[] }>(
    "flags.exposures",
    { env_id: env.id, key: flagKey, days: Number(days) },
    { staleTime: 0 },
  );
  const refsInput = { project_id: project.id, key: flagKey, limit: 100 };
  const refs = useInfiniteQuery({
    queryKey: ["flags.code_refs", refsInput],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ refs: CodeRef[]; next: string | null }>(
        "flags.code_refs",
        { ...refsInput, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const snippet = sdkSnippet(f);
  const allRefs = refs.data?.pages.flatMap((p) => p.refs) ?? [];

  const series = exposures.data?.series ?? [];
  const totals = new Map<string, number>();
  for (const r of series) totals.set(r.variant, (totals.get(r.variant) ?? 0) + r.exposures);
  const top = [...totals].sort((a, b) => b[1] - a[1])[0];
  const total = [...totals.values()].reduce((a, n) => a + n, 0);
  const refColumns: Column<CodeRef>[] = [
    {
      id: "location",
      header: t("flags.location"),
      title: (r) => `${r.path}:${r.line}`,
      cell: (r) => (
        <span className="truncate text-mono">
          {r.path}:{r.line}
        </span>
      ),
    },
    {
      id: "repo",
      header: t("flags.repo"),
      title: (r) => r.repo,
      cell: (r) => <span className="truncate text-mono text-muted-foreground">{r.repo}</span>,
    },
    {
      id: "branch",
      header: t("flags.branch"),
      cell: (r) => <span className="text-mono">{r.branch}</span>,
    },
    {
      id: "commit",
      header: t("flags.commit"),
      cell: (r) => <code className="text-mono">{r.commit_sha.slice(0, 12)}</code>,
    },
    {
      id: "uploaded",
      header: t("flags.uploaded"),
      cell: (r) => (
        <time dateTime={r.uploaded_at} title={formatDateTime(r.uploaded_at)}>
          {formatAgo(r.uploaded_at)}
        </time>
      ),
    },
  ];

  return (
    <div className="flex min-w-0 flex-col gap-8">
      <KpiStrip label={t("flags.usage_kpis")}>
        <KpiCard
          compare={false}
          label={t("flags.kpi_exposures", { n: days })}
          value={
            exposures.isError
              ? null
              : exposures.isPending
                ? undefined
                : series.reduce((a, r) => a + r.exposures, 0)
          }
          loading={exposures.isPending}
          error={exposures.isError}
          series={columns(series).days.map((d) =>
            series.filter((r) => r.day === d).reduce((a, r) => a + r.exposures, 0),
          )}
        />
        <KpiCard
          compare={false}
          label={t("flags.kpi_top_variant")}
          value={top && total > 0 ? top[1] / total : exposures.isPending ? undefined : null}
          format={(n) => `${(n * 100).toFixed(1)}%`}
          exact={(n) => `${(n * 100).toFixed(2)}%`}
          loading={exposures.isPending}
          error={exposures.isError}
          footer={
            top ? (
              <span className="text-muted-foreground">
                <code className="text-mono text-foreground">{top[0]}</code> ·{" "}
                {t("flags.kpi_top_share", { n: formatNumber(top[1]) })}
              </span>
            ) : undefined
          }
        />
        <KpiCard
          compare={false}
          label={t("flags.code_refs")}
          value={refs.isError ? null : refs.isPending ? undefined : allRefs.length}
          loading={refs.isPending}
          error={refs.isError}
        />
      </KpiStrip>

      <Panel className="p-4">
        {exposures.isError ? (
          <QueryError error={exposures.error} retry={() => exposures.refetch()} className="" />
        ) : exposures.isPending ? (
          <ChartSkeleton height={240} />
        ) : (
          <ExposureChart
            rows={series}
            title={t("flags.exposures_in", { env: env.name })}
            description={f.track_exposures ? t("flags.exposures_help") : t("flags.exposures_off")}
            actions={
              <Choice
                label={t("flags.range")}
                value={days}
                options={RANGES.map((d) => [d, t("flags.last_days", { n: d })])}
                onChange={setDays}
              />
            }
          />
        )}
      </Panel>

      <div className="grid min-w-0 items-start gap-6 xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]">
        <Section title={t("flags.code_refs")} description={t("flags.code_refs_help")}>
          {refs.isError ? (
            <QueryError error={refs.error} retry={() => refs.refetch()} className="" />
          ) : (
            <DataGrid
              id="flag-code-refs"
              label={t("flags.code_refs")}
              columns={refColumns}
              rows={refs.isPending ? undefined : allRefs}
              rowKey={(r) => `${r.repo}|${r.branch}|${r.path}|${r.line}`}
              loading={refs.isPending}
              controls={false}
              empty={
                <EmptyState
                  title={t("flags.no_code_refs")}
                  description={t("flags.scan_hint")}
                  action={<code className="text-mono">ket flags scan --repo . --branch main</code>}
                />
              }
              footer={
                refs.hasNextPage && (
                  <Button
                    size="sm"
                    variant="outline"
                    loading={refs.isFetchingNextPage}
                    onClick={() => refs.fetchNextPage()}
                  >
                    {t("flags.load_more")}
                  </Button>
                )
              }
            />
          )}
        </Section>

        <Section title={t("flags.snippet")} description={t("flags.snippet_help")}>
          <Panel className="flex flex-col divide-y">
            {(
              [
                ["flags.snippet_js", snippet.js],
                ["flags.snippet_react", snippet.react],
              ] as const
            ).map(([label, code]) => (
              <div key={label} className="flex min-w-0 flex-col gap-2 p-4">
                <span className="text-micro text-muted-foreground uppercase">{t(label)}</span>
                <pre className="overflow-auto rounded-lg bg-muted p-3 text-mono">{code}</pre>
              </div>
            ))}
          </Panel>
        </Section>
      </div>
    </div>
  );
}
