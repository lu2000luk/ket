// The flag in every environment of the project (05 §1 "per-environment state, copy/compare"): state per env,
// compare one with this env (`flags.diff` other_env_id), copy one's targeting here (`flags.copy_state`, dry run first).
import { useQueries } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { DiffView } from "@/components/flags/diff-view";
import { LocalityBadge } from "@/components/flags/kex-input";
import { ReviewDialog } from "@/components/flags/review-dialog";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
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
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { describeServe, type EnvFlag } from "@/lib/flags";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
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
  const copyOp = useOpMutation<EnvFlag>("flags.copy_state", {
    onSuccess: () => {
      toast.success(t("flags.copied", { from: copy?.name ?? "", to: env.name }));
      setCopy(null);
    },
  });
  const canWrite = can(project, "flags:write");

  return (
    <div className="flex flex-col gap-4">
      <Table aria-label={t("flags.env_states")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("flags.environment")}</TableHead>
            <TableHead>{t("flags.status")}</TableHead>
            <TableHead>{t("flags.version")}</TableHead>
            <TableHead>{t("flags.rules")}</TableHead>
            <TableHead>{t("flags.default_rule")}</TableHead>
            <TableHead>{t("flags.evaluated")}</TableHead>
            <TableHead>{t("flags.updated")}</TableHead>
            <TableHead />
          </TableRow>
        </TableHeader>
        <TableBody>
          {project.environments.map((e, i) => {
            const q = states[i];
            const s = q.data;
            const here = e.id === env.id;
            return (
              <TableRow key={e.id}>
                <TableCell>
                  <span className="font-medium">{e.name}</span>{" "}
                  <span className="text-muted-foreground text-xs">
                    {t(`env.${e.kind}` as MessageKey)}
                  </span>
                  {here && (
                    <Badge variant="outline" className="ms-2">
                      {t("flags.this_env")}
                    </Badge>
                  )}
                </TableCell>
                {q.isPending ? (
                  <TableCell colSpan={7}>
                    <Skeleton className="h-5 w-full" />
                  </TableCell>
                ) : !s ? (
                  <TableCell colSpan={7} className="text-muted-foreground text-sm">
                    {t("flags.env_unavailable")}
                  </TableCell>
                ) : (
                  <>
                    <TableCell>
                      <Badge variant={s.enabled ? "success" : "secondary"}>
                        {s.enabled ? t("flags.on") : t("flags.off")}
                      </Badge>
                    </TableCell>
                    <TableCell className="tabular-nums">{s.version}</TableCell>
                    <TableCell className="tabular-nums">{s.rules.length}</TableCell>
                    <TableCell className="font-mono text-xs">
                      {describeServe(s.default_serve)}
                    </TableCell>
                    <TableCell>
                      <LocalityBadge locality={s.locality} />
                    </TableCell>
                    <TableCell className="text-xs">
                      {s.updated_at ? formatDateTime(s.updated_at) : "—"}
                    </TableCell>
                    <TableCell>
                      <div className="flex justify-end gap-1">
                        {!here && (
                          <>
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
                          </>
                        )}
                      </div>
                    </TableCell>
                  </>
                )}
              </TableRow>
            );
          })}
        </TableBody>
      </Table>
      {compare && (
        <Card>
          <CardHeader>
            <CardTitle>{t("flags.compare_title", { a: env.name, b: compare.name })}</CardTitle>
          </CardHeader>
          <CardPanel>
            {diff.isError ? (
              <QueryError error={diff.error} />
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
          </CardPanel>
        </Card>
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
