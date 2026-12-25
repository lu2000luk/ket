// One release (08 §2.5 `/releases/$releaseId`, keyed by version; 06 §2.7.3-§2.7.4): its health in this environment
// as a KPI strip (`release_health.get`, approximate or exact for ranges ≤ 7 days), its issues in the main column (new
// in it via `issues.list` first_release, regressed in it, all seen in it) and the sidebar of session counts and
// deploys here with "Mark deployed" (`releases.deploy`).

import type { UseQueryResult } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ExternalLink, Rocket } from "lucide-react";
import { type FormEvent, useState } from "react";
import { PriorityBadge, StateBadge } from "@/components/crashes/issue-parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, AsideSection, DetailLayout, Facts } from "@/components/detail";
import { OptionMenu } from "@/components/filter-bar";
import { ReleaseCommits, ReleaseNotes } from "@/components/forges/commits";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Section } from "@/components/page";
import {
  EmptyState,
  KpiStripSkeleton,
  ListSkeleton,
  NoAccess,
  QueryError,
} from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  formatRate,
  type Issue,
  type IssuePage,
  type Release,
  type ReleaseHealth,
  type ReleaseHealthRow,
  STATUSES,
} from "@/lib/crashes";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { dayRange } from "./$org.$project.$env.releases.index";

export const Route = createFileRoute("/$org/$project/$env/releases/$version")({
  head: () => ({ meta: [{ title: `${t("releases.title")} · Ket` }] }),
  component: ReleasePage,
});

function ReleasePage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "releases:read")) return <NoAccess />;
  return <ReleaseView />;
}

function ReleaseView() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const version = params.version;
  const [days, setDays] = useState("7");
  const [exact, setExact] = useState(false);
  const n = Number(days);
  const health = useOpQuery<ReleaseHealth>("release_health.get", {
    env_id: env.id,
    release: version,
    ...dayRange(n),
    ...(exact && n <= 7 ? { exact: true } : {}),
  });
  const rel = useOpQuery<{ releases: Release[] }>("releases.list", {
    project_id: project.id,
    version,
    limit: 1,
  });
  const release = rel.data?.releases.find((r) => r.version === version);
  const h = health.data?.releases.find((r) => r.release === version);
  return (
    <Page>
      <PageHeader
        loading={rel.isPending}
        breadcrumb={[
          {
            label: t("releases.title"),
            href: `/${params.org}/${params.project}/${params.env}/releases`,
          },
          { label: version },
        ]}
        title={<span className="break-all font-mono">{version}</span>}
        meta={
          release && (
            <>
              <span>
                {t("releases.first_seen_at", { at: formatDateTime(release.first_seen_at) })}
              </span>
              {release.source === "forge" &&
                (release.external_url ? (
                  <a
                    href={release.external_url}
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex items-center gap-1 underline-offset-4 hover:underline"
                  >
                    {t("rel.from_forge")}
                    <ExternalLink aria-hidden className="size-3" />
                  </a>
                ) : (
                  <span>{t("rel.from_forge")}</span>
                ))}
              {!release.semver && (
                <Tip label={t("releases.not_semver_help")}>
                  <span>{t("releases.not_semver")}</span>
                </Tip>
              )}
            </>
          )
        }
      />
      <Section
        title={t("releases.health")}
        actions={
          <>
            {n <= 7 && (
              <Label className="flex items-center gap-2 font-normal text-meta text-muted-foreground">
                <Switch checked={exact} onCheckedChange={setExact} />
                {t("releases.exact")}
              </Label>
            )}
            <OptionMenu
              label={t("releases.window")}
              value={days}
              options={["1", "7", "14", "30", "90"].map((d) => ({
                value: d,
                label: t("issues.last_days", { n: d }),
              }))}
              onChange={setDays}
            />
          </>
        }
      >
        <Health q={health} h={h} />
      </Section>
      <DetailLayout
        asideLabel={t("releases.details")}
        aside={
          <>
            {health.isPending ? (
              <AsideSection title={t("releases.sessions")}>
                <ListSkeleton rows={5} />
              </AsideSection>
            ) : (
              h && <Sessions h={h} />
            )}
            <Deploys version={version} release={release} q={rel} />
          </>
        }
      >
        {can(project, "issues:read") ? (
          <Issues version={version} />
        ) : (
          <p className="text-body text-muted-foreground">{t("releases.no_issue_read")}</p>
        )}
        {release?.source === "forge" && (
          <>
            <ReleaseNotes release={release} />
            <ReleaseCommits version={version} />
          </>
        )}
      </DetailLayout>
    </Page>
  );
}

function Health({ q, h }: { q: UseQueryResult<ReleaseHealth>; h: ReleaseHealthRow | undefined }) {
  if (q.isPending) return <KpiStripSkeleton count={4} />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  if (!h) return <EmptyState variant="no-results" title={t("releases.no_sessions")} />;
  const approx = q.data.approximate ? "≈ " : "";
  const rate = (n: number) => approx + formatRate(n);
  return (
    <>
      <KpiStrip label={t("releases.health")}>
        <KpiCard
          label={t("releases.crash_free_sessions")}
          value={h.crash_free_sessions}
          format={rate}
          exact={formatRate}
        />
        <KpiCard
          label={t("releases.crash_free_users")}
          value={h.crash_free_users}
          format={rate}
          exact={formatRate}
        />
        <KpiCard
          label={t("releases.adoption")}
          value={h.adoption}
          format={formatRate}
          exact={formatRate}
        />
        <KpiCard label={t("releases.sessions")} value={h.sessions} />
      </KpiStrip>
      {q.data.approximate && (
        <p className="text-meta text-muted-foreground">{t("releases.approx_help")}</p>
      )}
    </>
  );
}

function Sessions({ h }: { h: ReleaseHealthRow }) {
  return (
    <AsideSection title={t("releases.sessions")}>
      <Facts
        label={t("releases.sessions")}
        rows={[
          [t("releases.crashed_sessions"), <Num key="c" n={h.crashed_sessions} />],
          [t("releases.errored_sessions"), <Num key="e" n={h.errored_sessions} />],
          [t("releases.abnormal_sessions"), <Num key="a" n={h.abnormal_sessions} />],
          [t("issues.users"), <Num key="u" n={h.users} />],
          [t("releases.crashed_users"), <Num key="cu" n={h.crashed_users} />],
        ]}
      />
    </AsideSection>
  );
}

const Num = ({ n }: { n: number }) => <span className="tabular-nums">{formatNumber(n)}</span>;

type IssueTab = "new" | "regressed" | "seen";

function Issues({ version }: { version: string }) {
  const [status, setStatus] = useState<(typeof STATUSES)[number]>("unresolved");
  return (
    <Tabs defaultValue="new" className="min-w-0 gap-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <TabsList>
          <TabsTab value="new">{t("releases.new_issues")}</TabsTab>
          <TabsTab value="regressed">{t("releases.regressions")}</TabsTab>
          <TabsTab value="seen">{t("releases.all_issues")}</TabsTab>
        </TabsList>
        <OptionMenu
          label={t("issues.status")}
          value={status}
          options={STATUSES.map((s) => ({
            value: s,
            label: t(`issues.status_${s}` as MessageKey),
          }))}
          onChange={(v) => setStatus(v as typeof status)}
        />
      </div>
      {(["new", "regressed", "seen"] as IssueTab[]).map((tab) => (
        <TabsPanel key={tab} value={tab}>
          <IssueList version={version} tab={tab} status={status} />
        </TabsPanel>
      ))}
    </Tabs>
  );
}

function IssueList({ version, tab, status }: { version: string; tab: IssueTab; status: string }) {
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const filter =
    tab === "new"
      ? { first_release: version }
      : tab === "regressed"
        ? { release: version, substatus: "regressed" }
        : { release: version };
  // a regression is an unresolved state: the status picker does not apply to that tab
  const q = useOpPages<IssuePage>("issues.list", {
    env_id: env.id,
    ...filter,
    ...(tab === "regressed" ? {} : { status }),
    limit: 50,
  });
  const link = { org: params.org, project: params.project, env: params.env };
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const issues = q.data?.pages.flatMap((p) => p.issues);
  const columns: Column<Issue>[] = [
    {
      id: "issue",
      header: t("issues.issue"),
      title: (i) => i.title,
      cell: (i) => (
        <span className="flex min-w-0 flex-col gap-0.5 py-1.5">
          <Link
            to="/$org/$project/$env/issues/$issueId"
            params={{ ...link, issueId: i.id }}
            className="truncate font-medium outline-none hover:underline focus-visible:underline"
          >
            {i.title}
          </Link>
          <span className="flex items-center gap-2 font-normal text-meta text-muted-foreground">
            <span className="text-mono">{i.short_id}</span>
            <StateBadge issue={i} />
          </span>
        </span>
      ),
    },
    { id: "priority", header: t("issues.priority"), cell: (i) => <PriorityBadge issue={i} /> },
    {
      id: "events",
      header: t("issues.events"),
      numeric: true,
      cell: (i) => formatNumber(i.times_seen),
    },
    {
      id: "last_seen",
      header: t("issues.last_seen"),
      className: "whitespace-nowrap",
      cell: (i) => <Ago iso={i.last_seen_at} />,
    },
  ];
  return (
    <DataGrid
      id="release-issues"
      label={t(`releases.table_${tab}` as MessageKey)}
      columns={columns}
      rows={issues}
      rowKey={(i) => i.id}
      loading={q.isPending}
      controls={false}
      onOpen={(i) =>
        void navigate({
          to: "/$org/$project/$env/issues/$issueId",
          params: { ...link, issueId: i.id },
        })
      }
      empty={<EmptyState variant="no-results" title={t(`releases.none_${tab}` as MessageKey)} />}
      paging={q}
      footer={
        q.isError && (
          <QueryError error={q.error} retry={() => void q.fetchNextPage()} className="" />
        )
      }
    />
  );
}

function Deploys({
  version,
  release,
  q,
}: {
  version: string;
  release: Release | undefined;
  q: UseQueryResult<{ releases: Release[] }>;
}) {
  const { env, project } = Route.useRouteContext();
  const [url, setUrl] = useState("");
  const deploy = useOpMutation<unknown>("releases.deploy", {
    onSuccess: () => {
      setUrl("");
      toast.success(t("releases.deployed"));
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    deploy.mutate({ env_id: env.id, version, ...(url.trim() ? { url: url.trim() } : {}) });
  }
  const here = (release?.deploys ?? []).filter((d) => d.env_id === env.id);
  return (
    <AsideSection title={t("releases.deploys")}>
      {q.isPending ? (
        <ListSkeleton rows={2} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : here.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("releases.no_deploys")}</p>
      ) : (
        <ul className="flex flex-col gap-2 text-body">
          {here.map((d) => (
            <li key={d.id} className="flex min-w-0 flex-col">
              <span className="flex items-center gap-2">
                <Rocket aria-hidden className="size-3.5 text-muted-foreground" />
                <Ago iso={d.deployed_at} />
              </span>
              {d.url && (
                <a
                  href={d.url}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex min-w-0 items-center gap-1 ps-5.5 text-meta text-muted-foreground underline-offset-2 hover:underline"
                >
                  <span className="truncate">{d.url}</span>
                  <ExternalLink aria-hidden className="size-3 shrink-0" />
                </a>
              )}
            </li>
          ))}
        </ul>
      )}
      {can(project, "releases:write") && (
        <form className="flex flex-col gap-2" onSubmit={submit}>
          <Input
            aria-label={t("releases.deploy_url")}
            type="url"
            size="sm"
            maxLength={2000}
            placeholder={t("releases.deploy_url")}
            value={url}
            onChange={(e) => setUrl(e.target.value)}
          />
          <div>
            <Button type="submit" size="sm" variant="outline" loading={deploy.isPending}>
              <Rocket aria-hidden />
              {t("releases.mark_deployed", { env: env.name })}
            </Button>
          </div>
        </form>
      )}
    </AsideSection>
  );
}
