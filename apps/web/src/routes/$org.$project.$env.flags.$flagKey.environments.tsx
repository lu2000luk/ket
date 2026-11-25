// The flag in every environment of the project (05 §1 "per-environment state, copy/compare"): state per env,
// compare one with this env (`flags.diff` other_env_id), copy one's targeting here (`flags.copy_state`, dry run first).
import { useQueries } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { type ReactNode, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { DiffView } from "@/components/flags/diff-view";
import { LocalityBadge } from "@/components/flags/kex-input";
import { ReviewDialog } from "@/components/flags/review-dialog";
import { useApprovalSent } from "@/components/flags/use-flag";
import { Section } from "@/components/page";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { describeServe, type EnvFlag } from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can, type MeEnv } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/environments")({
  component: Environments,
});

function Environments() {
  const { project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const api = useApi();
  const [compare, setCompare] = useState<MeEnv | null>(null);
  const [copy, setCopy] = useState<MeEnv | null>(null);
  const states = useQueries({
    queries: project.environments.map((e) =>
      opQuery<EnvFlag>(api, "flags.get", { env_id: e.id, key: flagKey }),
    ),
  });
  const diff = useOpQuery<{ changes: Record<string, unknown> }>(
    "flags.diff",
    { env_id: env.id, key: flagKey, other_env_id: compare?.id },
    { enabled: compare !== null },
  );
  const sent = useApprovalSent();
  const copyOp = useOpMutation<EnvFlag>("flags.copy_state", {
    onSuccess: () => {
      toast.success(t("flags.copied", { from: copy?.name ?? "", to: env.name }));
      setCopy(null);
    },
    onError: (e) =>
      sent(e, () => {
        copyOp.reset();
        setCopy(null);
      }),
  });
  const canWrite = can(project, "flags:write");
  const stateOf = (e: MeEnv) => states[project.environments.indexOf(e)];
  // a cell of an env row: a skeleton while its flags.get runs, a dash when that env has no state
  const cell = (render: (s: EnvFlag) => ReactNode) => (e: MeEnv) => {
    const q = stateOf(e);
    if (q.isPending) return <Skeleton className="h-4 w-16" />;
    return q.data ? render(q.data) : <span className="text-muted-foreground">—</span>;
  };

  const columns: Column<MeEnv>[] = [
    {
      id: "env",
      header: t("flags.environment"),
      title: (e) => e.name,
      cell: (e) => (
        <span className="flex min-w-0 items-center gap-2" data-env-kind={e.kind}>
          <span aria-hidden className="h-4 w-1 shrink-0 rounded-full bg-(--env-accent)" />
          <span className="truncate font-medium">{e.name}</span>
          <span className="text-meta text-muted-foreground">
            {t(`env.${e.kind}` as MessageKey)}
          </span>
          {e.id === env.id && <StatusBadge tone="brand" label={t("flags.this_env")} />}
        </span>
      ),
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: cell((s) => (
        <StatusBadge
          tone={s.enabled ? "success" : "neutral"}
          label={s.enabled ? t("flags.on") : t("flags.off")}
        />
      )),
    },
    {
      id: "serving",
      header: t("flags.default_rule"),
      cell: cell((s) => (
        <span className="truncate text-mono" title={describeServe(s.default_serve)}>
          {describeServe(s.default_serve)}
        </span>
      )),
    },
    { id: "rules", header: t("flags.rules"), numeric: true, cell: cell((s) => s.rules.length) },
    { id: "version", header: t("flags.version"), numeric: true, cell: cell((s) => s.version) },
    {
      id: "evaluated",
      header: t("flags.evaluated"),
      defaultHidden: true,
      cell: cell((s) => <LocalityBadge locality={s.locality} />),
    },
    {
      id: "updated",
      header: t("flags.updated"),
      cell: cell((s) =>
        s.updated_at ? (
          <time dateTime={s.updated_at} title={formatDateTime(s.updated_at)}>
            {formatAgo(s.updated_at)}
          </time>
        ) : (
          "—"
        ),
      ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("flags.actions")}</span>,
      hideable: false,
      cell: (e) =>
        e.id === env.id || !stateOf(e).data ? null : (
          <div className="flex justify-end gap-1">
            <Button
              size="xs"
              variant="ghost"
              aria-label={t("flags.compare_with", { env: e.name })}
              onClick={() => setCompare(e)}
            >
              {t("flags.compare")}
            </Button>
            {canWrite && (
              <Button
                size="xs"
                variant="outline"
                aria-label={t("flags.copy_from", { from: e.name, to: env.name })}
                onClick={() => setCopy(e)}
              >
                {t("flags.copy_here")}
              </Button>
            )}
          </div>
        ),
    },
  ];

  return (
    <div className="flex min-w-0 flex-col gap-8">
      <Section title={t("flags.env_states")} description={t("flags.env_states_help")}>
        <DataGrid
          id="flag-envs"
          label={t("flags.env_states")}
          columns={columns}
          rows={project.environments}
          rowKey={(e) => e.id}
          onOpen={(e) => e.id !== env.id && setCompare(e)}
        />
      </Section>
      {compare && (
        <Section title={t("flags.compare_title", { a: env.name, b: compare.name })} bordered>
          <div className="p-4">
            {diff.isError ? (
              <QueryError error={diff.error} className="" />
            ) : diff.isPending ? (
              <Skeleton className="h-24 w-full" />
            ) : (
              <DiffView
                changes={diff.data.changes}
                label={t("flags.compare_title", { a: env.name, b: compare.name })}
                fromLabel={env.name}
                toLabel={compare.name}
              />
            )}
          </div>
        </Section>
      )}
      {copy && (
        <ReviewDialog
          open
          onOpenChange={(o) => {
            if (o) return;
            setCopy(null);
            copyOp.reset();
          }}
          title={t("flags.copy_title", { from: copy.name, to: env.name })}
          envId={env.id}
          envName={env.name}
          production={env.kind === "production"}
          flagKey={flagKey}
          preview={{ from_env_id: copy.id }}
          confirmLabel={t("flags.copy_here")}
          onConfirm={() => copyOp.mutate({ env_id: env.id, key: flagKey, from_env_id: copy.id })}
          pending={copyOp.isPending}
          error={copyOp.error}
        />
      )}
    </div>
  );
}
