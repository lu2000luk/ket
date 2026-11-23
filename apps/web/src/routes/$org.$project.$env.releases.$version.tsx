// One release (08 §2.5 `/releases/$releaseId`, keyed by version; 06 §2.7.3-§2.7.4): its health in this environment
// (`release_health.get`, approximate or exact for ranges ≤ 7 days), its deploys here and "Mark deployed"
// (`releases.deploy`), and its issues: new in it (`issues.list` first_release), regressed in it and all seen in it.
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowLeft, Rocket } from "lucide-react";
import { type FormEvent, useState } from "react";
import { IssueBadges } from "@/components/crashes/issue-parts";
import { Choice } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  formatRate,
  type IssuePage,
  type Release,
  type ReleaseHealth,
  STATUSES,
} from "@/lib/crashes";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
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
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const version = params.version;
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>
        <Button
          variant="ghost"
          size="sm"
          render={
            <Link
              to="/$org/$project/$env/releases"
              params={{ org: params.org, project: params.project, env: params.env }}
            />
          }
        >
          <ArrowLeft aria-hidden />
          {t("releases.back")}
        </Button>
      </div>
      <header className="flex flex-col gap-1">
        <p className="text-muted-foreground text-sm">{t("releases.release")}</p>
        <h1 className="break-all font-mono font-semibold text-2xl">{version}</h1>
      </header>
      <Health version={version} />
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(0,1fr)_22rem]">
        {can(project, "issues:read") ? (
          <Issues version={version} />
        ) : (
          <p className="text-muted-foreground text-sm">{t("releases.no_issue_read")}</p>
        )}
        <Deploys version={version} />
      </div>
    </div>
  );
}

function Health({ version }: { version: string }) {
  const { env } = Route.useRouteContext();
  const [days, setDays] = useState("7");
  const [exact, setExact] = useState(false);
  const n = Number(days);
  const q = useOpQuery<ReleaseHealth>("release_health.get", {
    env_id: env.id,
    release: version,
    ...dayRange(n),
    ...(exact && n <= 7 ? { exact: true } : {}),
  });
  const h = q.data?.releases.find((r) => r.release === version);
  const approx = q.data?.approximate ? "≈ " : "";
  const tile = (label: string, value: string) => (
    <div className="flex min-w-0 flex-col gap-0.5 rounded-lg border p-3">
      <span className="text-muted-foreground text-xs">{label}</span>
      <span className="font-semibold text-xl tabular-nums">{value}</span>
    </div>
  );
  return (
    <section className="flex flex-col gap-3" aria-label={t("releases.health")}>
      <div className="flex flex-wrap items-center gap-3">
        <h2 className="font-medium">{t("releases.health")}</h2>
        <Choice
          label={t("releases.window")}
          value={days}
          options={["1", "7", "14", "30", "90"].map((d) => ({
            value: d,
            label: t("issues.last_days", { n: d }),
          }))}
          onChange={setDays}
        />
        {n <= 7 && (
          <Label className="flex items-center gap-2 text-sm">
            <Switch checked={exact} onCheckedChange={setExact} />
            {t("releases.exact")}
          </Label>
        )}
      </div>
      {q.isPending ? (
        <Skeleton className="h-20 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !h ? (
        <p className="text-muted-foreground text-sm">{t("releases.no_sessions")}</p>
      ) : (
        <div className="grid grid-cols-2 gap-3 md:grid-cols-4 xl:grid-cols-7">
          {tile(t("releases.crash_free_sessions"), approx + formatRate(h.crash_free_sessions))}
          {tile(t("releases.crash_free_users"), approx + formatRate(h.crash_free_users))}
          {tile(t("releases.adoption"), formatRate(h.adoption))}
          {tile(t("releases.sessions"), formatNumber(h.sessions))}
          {tile(t("releases.crashed_sessions"), formatNumber(h.crashed_sessions))}
          {tile(t("releases.errored_sessions"), formatNumber(h.errored_sessions))}
          {tile(t("releases.abnormal_sessions"), formatNumber(h.abnormal_sessions))}
        </div>
      )}
    </section>
  );
}

type IssueTab = "new" | "regressed" | "seen";

function Issues({ version }: { version: string }) {
  const [status, setStatus] = useState<(typeof STATUSES)[number]>("unresolved");
  return (
    <Tabs defaultValue="new" className="min-w-0">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <TabsList>
          <TabsTab value="new">{t("releases.new_issues")}</TabsTab>
          <TabsTab value="regressed">{t("releases.regressions")}</TabsTab>
          <TabsTab value="seen">{t("releases.all_issues")}</TabsTab>
        </TabsList>
        <Choice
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
        <TabsPanel key={tab} value={tab} className="pt-4">
          <IssueList version={version} tab={tab} status={status} />
        </TabsPanel>
      ))}
    </Tabs>
  );
}

function IssueList({ version, tab, status }: { version: string; tab: IssueTab; status: string }) {
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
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
  if (q.isPending) return <Skeleton className="h-32 w-full" />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const issues = q.data.pages.flatMap((p) => p.issues);
  if (issues.length === 0)
    return (
      <p className="text-muted-foreground text-sm">{t(`releases.none_${tab}` as MessageKey)}</p>
    );
  return (
    <div className="flex flex-col gap-3">
      <Table aria-label={t(`releases.table_${tab}` as MessageKey)}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("issues.issue")}</TableHead>
            <TableHead className="text-end">{t("issues.events")}</TableHead>
            <TableHead>{t("issues.last_seen")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {issues.map((i) => (
            <TableRow key={i.id}>
              <TableCell className="max-w-xl">
                <Link
                  to="/$org/$project/$env/issues/$issueId"
                  params={{
                    org: params.org,
                    project: params.project,
                    env: params.env,
                    issueId: i.id,
                  }}
                  className="block truncate font-medium underline-offset-2 hover:underline"
                >
                  {i.title}
                </Link>
                <span className="flex flex-wrap items-center gap-1.5 text-muted-foreground text-xs">
                  <span className="font-mono">{i.short_id}</span>
                  <IssueBadges issue={i} />
                </span>
              </TableCell>
              <TableCell className="text-end tabular-nums">{formatNumber(i.times_seen)}</TableCell>
              <TableCell className="whitespace-nowrap">{formatAgo(i.last_seen_at)}</TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.isError && <QueryError error={q.error} retry={() => void q.fetchNextPage()} />}
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("crashes.load_more")}
          </Button>
        </div>
      )}
    </div>
  );
}

function Deploys({ version }: { version: string }) {
  const { env, project } = Route.useRouteContext();
  const q = useOpQuery<{ releases: Release[] }>("releases.list", {
    project_id: project.id,
    version,
    limit: 1,
  });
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
  const release = q.data?.releases.find((r) => r.version === version);
  const here = (release?.deploys ?? []).filter((d) => d.env_id === env.id);
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("releases.deploys")}</h2>
        </CardTitle>
        <CardDescription>
          {release
            ? t("releases.first_seen_at", { at: formatDateTime(release.first_seen_at) })
            : null}
        </CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {q.isPending ? (
          <Skeleton className="h-12 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : here.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("releases.no_deploys")}</p>
        ) : (
          <ul className="flex flex-col gap-1.5 text-sm">
            {here.map((d) => (
              <li key={d.id} className="flex flex-col">
                <time dateTime={d.deployed_at}>{formatDateTime(d.deployed_at)}</time>
                {d.url && (
                  <a
                    href={d.url}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="truncate text-muted-foreground text-xs underline-offset-2 hover:underline"
                  >
                    {d.url}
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
              maxLength={2000}
              placeholder={t("releases.deploy_url")}
              value={url}
              onChange={(e) => setUrl(e.target.value)}
            />
            <div>
              <Button type="submit" variant="outline" loading={deploy.isPending}>
                <Rocket aria-hidden />
                {t("releases.mark_deployed", { env: env.name })}
              </Button>
            </div>
          </form>
        )}
      </CardPanel>
    </Card>
  );
}
