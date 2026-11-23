// Releases (08 §2.5 `/releases`, 06 §2.7.3-§2.7.4): the project's releases (`releases.list`, version search, keyset
// pages) joined with this environment's release health over a day range (`release_health.get`: crash-free sessions
// and users, adoption, sessions) and the latest deploy here; create a release (`releases.create`).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Package, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Progress } from "@/components/ui/progress";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatRate, type Release, type ReleaseHealth } from "@/lib/crashes";
import { formatAgo, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export interface ReleaseSearch {
  query?: string;
  days?: 14 | 30 | 90;
}

export function parseReleaseSearch(s: Record<string, unknown>): ReleaseSearch {
  const days = Number(s.days);
  const out: ReleaseSearch = {
    query: typeof s.query === "string" && s.query && s.query.length <= 200 ? s.query : undefined,
    days: days === 14 || days === 30 || days === 90 ? days : undefined,
  };
  return Object.fromEntries(
    Object.entries(out).filter(([, v]) => v !== undefined),
  ) as ReleaseSearch;
}

export const Route = createFileRoute("/$org/$project/$env/releases/")({
  validateSearch: parseReleaseSearch,
  head: () => ({ meta: [{ title: `${t("releases.title")} · Ket` }] }),
  component: ReleasesPage,
});

/** `from` / `to` (UTC dates) of the last `days` days, today included. */
export function dayRange(days: number, now = new Date()) {
  const to = now.toISOString().slice(0, 10);
  const from = new Date(now.getTime() - (days - 1) * 86_400_000).toISOString().slice(0, 10);
  return { from, to };
}

function ReleasesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = useNavigate({ from: Route.fullPath });
  const [creating, setCreating] = useState(false);
  const [query, setQuery] = useState(search.query ?? "");
  if (!can(project, "releases:read")) return <NoAccess />;
  return (
    <div className="flex flex-col gap-4 p-6">
      <PageHeader
        title={t("releases.title")}
        description={t("releases.subtitle")}
        actions={
          can(project, "releases:write") && (
            <Button onClick={() => setCreating(true)}>
              <Plus aria-hidden />
              {t("releases.new")}
            </Button>
          )
        }
      />
      <div className="flex flex-wrap items-end gap-3">
        <form
          aria-label={t("releases.search")}
          className="flex gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            void navigate({ search: parseReleaseSearch({ ...search, query: query.trim() }) });
          }}
        >
          <Input
            aria-label={t("releases.search")}
            placeholder={t("releases.search")}
            value={query}
            maxLength={200}
            onChange={(e) => setQuery(e.target.value)}
          />
          <Button type="submit" variant="outline">
            {t("issues.search_go")}
          </Button>
        </form>
        <Field>
          <FieldLabel>{t("releases.window")}</FieldLabel>
          <Choice
            label={t("releases.window")}
            value={String(search.days ?? 7)}
            options={[7, 14, 30, 90].map((d) => ({
              value: String(d),
              label: t("issues.last_days", { n: d }),
            }))}
            onChange={(v) =>
              void navigate({
                search: parseReleaseSearch({ ...search, days: v === "7" ? undefined : Number(v) }),
              })
            }
          />
        </Field>
      </div>
      <ReleaseTable search={search} />
      <CreateRelease open={creating} onOpenChange={setCreating} />
    </div>
  );
}

function ReleaseTable({ search }: { search: ReleaseSearch }) {
  const api = useApi();
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const input = { project_id: project.id, query: search.query, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["releases.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ releases: Release[]; next: string | null }>(
        "releases.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const health = useOpQuery<ReleaseHealth>("release_health.get", {
    env_id: env.id,
    ...dayRange(search.days ?? 7),
    limit: 200,
  });
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.releases);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Package aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("releases.empty")}</EmptyTitle>
          <EmptyDescription>{t("releases.empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );
  const byVersion = new Map((health.data?.releases ?? []).map((h) => [h.release, h]));
  const approx = health.data?.approximate ? "≈ " : "";
  return (
    <>
      {health.isError && <QueryError error={health.error} retry={() => health.refetch()} />}
      <Table aria-label={t("releases.title")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("releases.version")}</TableHead>
            <TableHead className="text-end">{t("releases.crash_free_sessions")}</TableHead>
            <TableHead className="text-end">{t("releases.crash_free_users")}</TableHead>
            <TableHead>{t("releases.adoption")}</TableHead>
            <TableHead className="text-end">{t("releases.sessions")}</TableHead>
            <TableHead>{t("releases.first_seen")}</TableHead>
            <TableHead>{t("releases.last_deploy")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r) => {
            const h = byVersion.get(r.version);
            const deploy = r.deploys.find((d) => d.env_id === env.id);
            return (
              <TableRow key={r.id}>
                <TableCell>
                  <Link
                    to="/$org/$project/$env/releases/$version"
                    params={{ ...params, version: r.version }}
                    className="font-medium font-mono underline-offset-2 hover:underline"
                  >
                    {r.version}
                  </Link>
                  {!r.semver && (
                    <Badge
                      variant="outline"
                      size="sm"
                      className="ms-2"
                      title={t("releases.not_semver_help")}
                    >
                      {t("releases.not_semver")}
                    </Badge>
                  )}
                </TableCell>
                <TableCell className="text-end tabular-nums">
                  {health.isPending ? "…" : h ? approx + formatRate(h.crash_free_sessions) : "—"}
                </TableCell>
                <TableCell className="text-end tabular-nums">
                  {health.isPending ? "…" : h ? approx + formatRate(h.crash_free_users) : "—"}
                </TableCell>
                <TableCell className="min-w-32">
                  {h ? (
                    <div className="flex items-center gap-2">
                      <Progress
                        value={Math.min(100, h.adoption * 100)}
                        aria-label={t("releases.adoption_of", { v: r.version })}
                        className="w-20"
                      />
                      <span className="text-xs tabular-nums">{formatRate(h.adoption)}</span>
                    </div>
                  ) : (
                    "—"
                  )}
                </TableCell>
                <TableCell className="text-end tabular-nums">
                  {h ? formatNumber(h.sessions) : "—"}
                </TableCell>
                <TableCell className="whitespace-nowrap">
                  <time dateTime={r.first_seen_at} title={r.first_seen_at}>
                    {formatAgo(r.first_seen_at)}
                  </time>
                </TableCell>
                <TableCell className="whitespace-nowrap">
                  {deploy ? (
                    <time dateTime={deploy.deployed_at} title={deploy.deployed_at}>
                      {formatAgo(deploy.deployed_at)}
                    </time>
                  ) : (
                    <span className="text-muted-foreground">{t("releases.not_deployed")}</span>
                  )}
                </TableCell>
              </TableRow>
            );
          })}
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
    </>
  );
}

function CreateRelease({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [version, setVersion] = useState("");
  const create = useOpMutation<Release>("releases.create", {
    onSuccess: (r) => {
      onOpenChange(false);
      setVersion("");
      toast.success(t("releases.created"));
      void navigate({
        to: "/$org/$project/$env/releases/$version",
        params: { ...params, version: r.version },
      });
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (version.trim()) create.mutate({ project_id: project.id, version: version.trim() });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("releases.new")}</DialogTitle>
            <DialogDescription>{t("releases.new_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("releases.version")}</FieldLabel>
              <Input
                required
                maxLength={200}
                value={version}
                placeholder={t("crashes.release_placeholder")}
                onChange={(e) => setVersion(e.target.value)}
                autoFocus
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("releases.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
