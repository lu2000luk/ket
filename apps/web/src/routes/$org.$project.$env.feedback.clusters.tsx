// AI triage clusters (06 §3.4): `feedback_clusters.list` by status, each cluster's feedback through the inbox
// (`cluster_id`), rename / describe / close / reopen (`feedback_clusters.update`) and a hand-set issue link
// (`feedback_clusters.link_issue`; triage never links on its own).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowLeft, Layers } from "lucide-react";
import { type FormEvent, useState } from "react";
import { useFeedbackSettings } from "@/components/feedback/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpMutation } from "@/lib/api";
import type { Cluster } from "@/lib/feedback";
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const CLUSTER_STATUSES = ["open", "closed", "merged"] as const;
type ClusterStatus = (typeof CLUSTER_STATUSES)[number];

export const Route = createFileRoute("/$org/$project/$env/feedback/clusters")({
  validateSearch: (s: Record<string, unknown>): { status?: ClusterStatus } => {
    const status = CLUSTER_STATUSES.find((x) => x === s.status);
    return status && status !== "open" ? { status } : {};
  },
  head: () => ({ meta: [{ title: `${t("fb.clusters")} · Ket` }] }),
  component: ClustersPage,
});

function ClustersPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const { status = "open" } = Route.useSearch();
  const settings = useFeedbackSettings(project.id, env.id);
  if (!can(project, "feedback:read")) return <NoAccess />;
  const triageOff = settings.data?.effective.ai_triage === false;
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>
        <Button
          variant="ghost"
          size="sm"
          render={<Link to="/$org/$project/$env/feedback" params={params} />}
        >
          <ArrowLeft aria-hidden />
          {t("fb.back")}
        </Button>
      </div>
      <header>
        <h1 className="font-semibold text-2xl">{t("fb.clusters")}</h1>
        <p className="text-muted-foreground text-sm">{t("fb.clusters_body")}</p>
      </header>
      {triageOff && (
        <Alert variant="info">
          <AlertDescription>
            <p>
              {t("fb.clusters_off")}{" "}
              <Link
                to="/$org/$project/$env/settings/feedback"
                params={params}
                className="underline underline-offset-2"
              >
                {t("fb.settings")}
              </Link>
            </p>
          </AlertDescription>
        </Alert>
      )}
      <nav aria-label={t("fb.cluster_status")}>
        <SegmentedControl>
          {CLUSTER_STATUSES.map((s) => (
            <SegmentedControlItem
              key={s}
              aria-current={status === s ? "page" : undefined}
              render={
                <Link
                  to="/$org/$project/$env/feedback/clusters"
                  params={params}
                  search={s === "open" ? {} : { status: s }}
                />
              }
            >
              {t(`fb.cluster_${s}` as MessageKey)}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
      </nav>
      <ClusterTable status={status} />
    </div>
  );
}

interface ClusterPage {
  clusters: Cluster[];
  next: string | null;
}

function ClusterTable({ status }: { status: ClusterStatus }) {
  const api = useApi();
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const [editing, setEditing] = useState<{ c: Cluster; mode: "edit" | "issue" } | null>(null);
  const input = { env_id: env.id, status, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["feedback_clusters.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<ClusterPage>("feedback_clusters.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const update = useOpMutation<Cluster>("feedback_clusters.update", {
    onSuccess: () => toast.success(t("fb.saved")),
    onError: (e) => toast.error(e),
  });
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-48 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.clusters);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Layers aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("fb.clusters_empty")}</EmptyTitle>
          <EmptyDescription>{t("fb.clusters_empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );
  const writable = can(project, "feedback:write");
  return (
    <>
      <Table aria-label={t("fb.clusters")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("fb.cluster_title")}</TableHead>
            <TableHead className="text-end">{t("fb.cluster_size")}</TableHead>
            <TableHead>{t("fb.issue")}</TableHead>
            <TableHead>{t("fb.updated")}</TableHead>
            {writable && <TableHead className="sr-only">{t("fb.opt_actions")}</TableHead>}
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((c) => (
            <TableRow key={c.id}>
              <TableCell className="max-w-xl">
                <Link
                  to="/$org/$project/$env/feedback"
                  params={params}
                  search={{ cluster_id: c.id }}
                  className="block truncate font-medium underline-offset-2 hover:underline focus-visible:underline"
                >
                  {c.title}
                </Link>
                {c.summary && (
                  <span className="line-clamp-2 text-muted-foreground text-xs">{c.summary}</span>
                )}
                {c.title_edited && (
                  <Badge variant="outline" size="sm" className="mt-1">
                    {t("fb.title_edited")}
                  </Badge>
                )}
              </TableCell>
              <TableCell className="text-end tabular-nums">{formatNumber(c.size)}</TableCell>
              <TableCell className="font-mono text-xs">
                {c.issue_id ?? <span className="text-muted-foreground">—</span>}
              </TableCell>
              <TableCell className="whitespace-nowrap text-sm">
                <time dateTime={c.updated_at}>{formatAgo(c.updated_at)}</time>
              </TableCell>
              {writable && (
                <TableCell>
                  {c.status !== "merged" && (
                    <div className="flex justify-end gap-1">
                      <Button
                        size="xs"
                        variant="ghost"
                        aria-label={t("fb.cluster_edit_named", { title: c.title })}
                        onClick={() => setEditing({ c, mode: "edit" })}
                      >
                        {t("fb.edit")}
                      </Button>
                      <Button
                        size="xs"
                        variant="ghost"
                        aria-label={t("fb.cluster_link_named", { title: c.title })}
                        onClick={() => setEditing({ c, mode: "issue" })}
                      >
                        {t("fb.link_issue")}
                      </Button>
                      <Button
                        size="xs"
                        variant="ghost"
                        aria-label={t(
                          c.status === "open"
                            ? "fb.cluster_close_named"
                            : "fb.cluster_reopen_named",
                          { title: c.title },
                        )}
                        onClick={() =>
                          update.mutate({
                            env_id: env.id,
                            id: c.id,
                            status: c.status === "open" ? "closed" : "open",
                          })
                        }
                      >
                        {c.status === "open" ? t("fb.close") : t("fb.reopen")}
                      </Button>
                    </div>
                  )}
                </TableCell>
              )}
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("fb.load_more")}
          </Button>
        </div>
      )}
      {editing?.mode === "edit" && <EditCluster c={editing.c} onClose={() => setEditing(null)} />}
      {editing?.mode === "issue" && <LinkIssue c={editing.c} onClose={() => setEditing(null)} />}
    </>
  );
}

function EditCluster({ c, onClose }: { c: Cluster; onClose: () => void }) {
  const { env } = Route.useRouteContext();
  const [title, setTitle] = useState(c.title);
  const [summary, setSummary] = useState(c.summary ?? "");
  const save = useOpMutation<Cluster>("feedback_clusters.update", {
    onSuccess: () => {
      toast.success(t("fb.saved"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    const patch: Record<string, unknown> = {};
    if (title.trim() !== c.title) patch.title = title.trim();
    if (summary.trim() !== (c.summary ?? "")) patch.summary = summary.trim() || null;
    if (Object.keys(patch).length === 0) return onClose();
    save.mutate({ env_id: env.id, id: c.id, ...patch });
  }
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("fb.cluster_edit")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("fb.cluster_title")}</FieldLabel>
              <Input
                value={title}
                required
                maxLength={200}
                onChange={(e) => setTitle(e.target.value)}
              />
              <FieldDescription>{t("fb.title_edit_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("fb.cluster_summary")}</FieldLabel>
              <Textarea
                value={summary}
                rows={4}
                maxLength={2000}
                onChange={(e) => setSummary(e.target.value)}
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={save.isPending} disabled={!title.trim()}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function LinkIssue({ c, onClose }: { c: Cluster; onClose: () => void }) {
  const { env } = Route.useRouteContext();
  const [issue, setIssue] = useState(c.issue_id ?? "");
  const link = useOpMutation<Cluster>("feedback_clusters.link_issue", {
    onSuccess: () => {
      toast.success(t("fb.saved"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  const send = (issue_id: string | null) => link.mutate({ env_id: env.id, id: c.id, issue_id });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            send(issue.trim() || null);
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("fb.link_issue_title", { title: c.title })}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("fb.issue_id")}</FieldLabel>
              <Input
                value={issue}
                className="font-mono"
                placeholder="iss_…"
                onChange={(e) => setIssue(e.target.value)}
              />
              <FieldDescription>{t("fb.link_issue_help")}</FieldDescription>
            </Field>
          </DialogPanel>
          <DialogFooter>
            {c.issue_id && (
              <Button type="button" variant="destructive-outline" onClick={() => send(null)}>
                {t("fb.unlink")}
              </Button>
            )}
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={link.isPending} disabled={!issue.trim()}>
              {t("fb.link")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
