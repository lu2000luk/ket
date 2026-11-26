// Revisions (05 §2.1 flag_revisions): this env's state versions or the definition's, newest first; each one's diff
// against the one before or against now (`flags.diff`) beside the list, and restoring a state version (dry run
// first).
import { createFileRoute } from "@tanstack/react-router";
import { FileDiff, GitCompareArrows, RotateCcw } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { DiffView } from "@/components/flags/diff-view";
import { ReviewDialog } from "@/components/flags/review-dialog";
import { useApprovalSent, useFlag } from "@/components/flags/use-flag";
import { Panel, Section } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/history")({
  component: History,
});

interface Revision {
  version: number;
  env_id: string | null;
  actor_kind: string;
  actor_id: string;
  comment: string | null;
  created_at: string;
}

const PAGE = 50;

function History() {
  const { project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  const [definition, setDefinition] = useState(false);
  const [before, setBefore] = useState<number[]>([]);
  const [selected, setSelected] = useState<{ v: number; against: "previous" | "current" } | null>(
    null,
  );
  const [restore, setRestore] = useState<number | null>(null);

  const cursor = before.at(-1);
  const q = useOpQuery<{ revisions: Revision[] }>("flags.list_revisions", {
    env_id: env.id,
    key: flagKey,
    limit: PAGE,
    ...(definition ? { definition: true } : {}),
    ...(cursor ? { before: cursor } : {}),
  });
  const revisions = q.data?.revisions ?? [];
  const latest = definition ? (before.length === 0 ? revisions[0]?.version : undefined) : f.version;

  const diff = useOpQuery<{ changes: Record<string, unknown> }>(
    "flags.diff",
    selected
      ? {
          env_id: env.id,
          key: flagKey,
          ...(definition ? { definition: true } : {}),
          ...(selected.against === "previous"
            ? { to_version: selected.v }
            : { from_version: selected.v }),
        }
      : {},
    { enabled: selected !== null && !(selected.against === "previous" && selected.v === 1) },
  );

  const sent = useApprovalSent();
  const restoreOp = useOpMutation<EnvFlag>("flags.restore_revision", {
    onSuccess: (saved) => {
      setRestore(null);
      toast.success(t("flags.restored_version", { v: restore ?? 0, n: saved.version }));
    },
    onError: (e) =>
      sent(e, () => {
        restoreOp.reset();
        setRestore(null);
      }),
  });

  const canRestore = !definition && can(project, "flags:write");
  const columns: Column<Revision>[] = [
    {
      id: "version",
      header: t("flags.version"),
      // the first column truncates to the free width by default; the version and its badge stay whole
      className: "w-auto max-w-none",
      cell: (r) => (
        <span className="flex items-center gap-2 whitespace-nowrap tabular-nums">
          <span className="font-medium">v{r.version}</span>
          {r.version === latest && <StatusBadge tone="brand" label={t("flags.current")} />}
        </span>
      ),
    },
    {
      id: "when",
      header: t("flags.changed_at"),
      cell: (r) => (
        <time dateTime={r.created_at} title={formatDateTime(r.created_at)}>
          {formatAgo(r.created_at)}
        </time>
      ),
    },
    {
      id: "who",
      header: t("flags.changed_by"),
      title: (r) => `${r.actor_kind}:${r.actor_id}`,
      cell: (r) => (
        <span className="truncate text-mono text-muted-foreground">
          {r.actor_kind}:{r.actor_id}
        </span>
      ),
    },
    {
      id: "comment",
      header: t("flags.comment"),
      title: (r) => r.comment ?? undefined,
      cell: (r) => <span className="truncate">{r.comment ?? ""}</span>,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("flags.actions")}</span>,
      hideable: false,
      cell: (r) => (
        <div className="flex justify-end gap-1">
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("flags.show_changes_of", { v: r.version })}
            title={t("flags.show_changes")}
            onClick={() => setSelected({ v: r.version, against: "previous" })}
          >
            <FileDiff aria-hidden />
          </Button>
          {r.version !== latest && (
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("flags.compare_current_of", { v: r.version })}
              title={t("flags.compare_current")}
              onClick={() => setSelected({ v: r.version, against: "current" })}
            >
              <GitCompareArrows aria-hidden />
            </Button>
          )}
          {canRestore && r.version !== latest && (
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("flags.restore_version_of", { v: r.version })}
              title={t("flags.restore_version")}
              onClick={() => setRestore(r.version)}
            >
              <RotateCcw aria-hidden />
            </Button>
          )}
        </div>
      ),
    },
  ];

  return (
    <div className="grid min-w-0 items-start gap-6 xl:grid-cols-[minmax(0,1fr)_minmax(0,22rem)]">
      <Section title={t("flags.revisions")} description={t("flags.revisions_help")}>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : (
          <DataGrid
            id="flag-revisions"
            label={t("flags.revisions")}
            columns={columns}
            rows={q.isPending ? undefined : revisions}
            rowKey={(r) => String(r.version)}
            loading={q.isPending}
            onOpen={(r) => setSelected({ v: r.version, against: "previous" })}
            toolbar={
              <Tabs
                value={definition ? "definition" : "state"}
                onValueChange={(v) => {
                  setDefinition(v === "definition");
                  setBefore([]);
                  setSelected(null);
                }}
              >
                <TabsList aria-label={t("flags.history_of")}>
                  <TabsTab value="state">{t("flags.history_state", { env: env.name })}</TabsTab>
                  <TabsTab value="definition">{t("flags.history_definition")}</TabsTab>
                </TabsList>
              </Tabs>
            }
            empty={<EmptyState title={t("flags.revisions_none")} />}
            footer={
              (before.length > 0 || revisions.length === PAGE) && (
                <div className="flex gap-2">
                  {before.length > 0 && (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => setBefore((b) => b.slice(0, -1))}
                    >
                      {t("flags.newer")}
                    </Button>
                  )}
                  {revisions.length === PAGE && (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() =>
                        setBefore((b) => [...b, revisions[revisions.length - 1].version])
                      }
                    >
                      {t("flags.older")}
                    </Button>
                  )}
                </div>
              )
            }
          />
        )}
      </Section>
      <Section
        className="xl:sticky xl:top-6"
        title={
          selected
            ? selected.against === "previous"
              ? t("flags.changes_in", { v: selected.v })
              : t("flags.changes_since", { v: selected.v })
            : t("flags.changes")
        }
      >
        <Panel className="p-4">
          {!selected ? (
            <EmptyState
              title={t("flags.history_pick")}
              description={t("flags.history_pick_body")}
            />
          ) : selected.against === "previous" && selected.v === 1 ? (
            <p className="text-meta text-muted-foreground">{t("flags.first_version")}</p>
          ) : diff.isError ? (
            <QueryError error={diff.error} className="" />
          ) : diff.isPending ? (
            <Skeleton className="h-24 w-full" />
          ) : (
            <DiffView changes={diff.data.changes} label={t("flags.revision_diff")} />
          )}
        </Panel>
      </Section>
      {restore !== null && (
        <ReviewDialog
          open
          onOpenChange={(o) => {
            if (o) return;
            setRestore(null);
            restoreOp.reset();
          }}
          title={t("flags.restore_title", { v: restore, env: env.name })}
          envId={env.id}
          envName={env.name}
          production={env.kind === "production"}
          flagKey={flagKey}
          preview={{ revision: restore }}
          confirmLabel={t("flags.restore_version")}
          onConfirm={() => restoreOp.mutate({ env_id: env.id, key: flagKey, version: restore })}
          pending={restoreOp.isPending}
          error={restoreOp.error}
        />
      )}
    </div>
  );
}
