// Revisions (05 §2.1 flag_revisions): this env's state versions or the definition's, newest first; each one's diff
// against the one before or against now (`flags.diff`), and restoring a state version (dry run first).
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { DiffView } from "@/components/flags/diff-view";
import { ReviewDialog } from "@/components/flags/review-dialog";
import { useFlag } from "@/components/flags/use-flag";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { formatDateTime, t } from "@/lib/i18n";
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

  const restoreOp = useOpMutation<EnvFlag>("flags.restore_revision", {
    onSuccess: (saved) => {
      setRestore(null);
      toast.success(t("flags.restored_version", { v: restore ?? 0, n: saved.version }));
    },
  });

  return (
    <div className="flex flex-col gap-4">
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
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : (
        <Table aria-label={t("flags.revisions")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("flags.version")}</TableHead>
              <TableHead>{t("flags.changed_at")}</TableHead>
              <TableHead>{t("flags.changed_by")}</TableHead>
              <TableHead>{t("flags.comment")}</TableHead>
              <TableHead />
            </TableRow>
          </TableHeader>
          <TableBody>
            {revisions.map((r) => (
              <TableRow
                key={r.version}
                data-state={selected?.v === r.version ? "selected" : undefined}
              >
                <TableCell className="tabular-nums">
                  {r.version}
                  {r.version === latest && (
                    <span className="ms-2 text-muted-foreground text-xs">{t("flags.current")}</span>
                  )}
                </TableCell>
                <TableCell>{formatDateTime(r.created_at)}</TableCell>
                <TableCell
                  className="max-w-48 truncate font-mono text-xs"
                  title={`${r.actor_kind}:${r.actor_id}`}
                >
                  {r.actor_kind}:{r.actor_id}
                </TableCell>
                <TableCell className="max-w-80 break-words text-sm">{r.comment ?? ""}</TableCell>
                <TableCell>
                  <div className="flex justify-end gap-1">
                    <Button
                      size="xs"
                      variant="ghost"
                      aria-label={t("flags.show_changes_of", { v: r.version })}
                      onClick={() => setSelected({ v: r.version, against: "previous" })}
                    >
                      {t("flags.show_changes")}
                    </Button>
                    {r.version !== latest && (
                      <Button
                        size="xs"
                        variant="ghost"
                        aria-label={t("flags.compare_current_of", { v: r.version })}
                        onClick={() => setSelected({ v: r.version, against: "current" })}
                      >
                        {t("flags.compare_current")}
                      </Button>
                    )}
                    {!definition && r.version !== latest && can(project, "flags:write") && (
                      <Button
                        size="xs"
                        variant="outline"
                        aria-label={t("flags.restore_version_of", { v: r.version })}
                        onClick={() => setRestore(r.version)}
                      >
                        {t("flags.restore_version")}
                      </Button>
                    )}
                  </div>
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      <div className="flex gap-2">
        {before.length > 0 && (
          <Button variant="outline" size="sm" onClick={() => setBefore((b) => b.slice(0, -1))}>
            {t("flags.newer")}
          </Button>
        )}
        {revisions.length === PAGE && (
          <Button
            variant="outline"
            size="sm"
            onClick={() => setBefore((b) => [...b, revisions[revisions.length - 1].version])}
          >
            {t("flags.older")}
          </Button>
        )}
      </div>
      {selected && (
        <Card>
          <CardHeader>
            <CardTitle>
              {selected.against === "previous"
                ? t("flags.changes_in", { v: selected.v })
                : t("flags.changes_since", { v: selected.v })}
            </CardTitle>
          </CardHeader>
          <CardPanel>
            {selected.against === "previous" && selected.v === 1 ? (
              <p className="text-muted-foreground text-sm">{t("flags.first_version")}</p>
            ) : diff.isError ? (
              <QueryError error={diff.error} />
            ) : diff.isPending ? (
              <Skeleton className="h-24 w-full" />
            ) : (
              <DiffView changes={diff.data.changes} label={t("flags.revision_diff")} />
            )}
          </CardPanel>
        </Card>
      )}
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
