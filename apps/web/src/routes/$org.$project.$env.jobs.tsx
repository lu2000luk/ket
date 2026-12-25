// /jobs (08 §2.5, 03 §10): script cron schedules of this env (pause, resume, run now) and durable-job dead
// letters (retry, delete).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Pause, Play, RotateCcw, Trash2 } from "lucide-react";
import { useState } from "react";
import { Json, Page, PageHeader, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Disclosure } from "@/components/ui/disclosure";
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
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/jobs")({ component: Jobs });

interface DeadLetter {
  id: number;
  hook?: string;
  worker?: string;
  attempts?: number;
  max_attempts?: number;
  errors?: unknown[];
  inserted_at?: string;
  discarded_at?: string | null;
}

function Jobs() {
  return (
    <Page>
      <PageHeader title={t("jobs.title")} />
      <Schedules />
      <DeadLetters />
    </Page>
  );
}

function Schedules() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpAll<Out<"script_schedules.list">>("script_schedules.list", {
    env_id: env.id,
    limit: 200,
  });
  const update = useOpMutation("script_schedules.update", {
    onSuccess: () => invalidateOp(qc, "script_schedules.list"),
    onError: (e) => toast.error(e),
  });
  const run = useOpMutation<Out<"script_schedules.run">>("script_schedules.run", {
    onSuccess: (r) => toast.success(t("jobs.queued", { job: r.job_id ?? 0 })),
    onError: (e) => toast.error(e),
  });
  const deploy = can(project, "scripts:deploy");
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("jobs.schedules")}</CardTitle>
        <CardDescription>{t("jobs.schedules_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : !q.data ? (
          <Skeleton className="h-24 w-full" />
        ) : (q.data.schedules ?? []).length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("jobs.no_schedules")}</p>
        ) : (
          <Table aria-label={t("jobs.schedules")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("jobs.script")}</TableHead>
                <TableHead>{t("jobs.name")}</TableHead>
                <TableHead>{t("jobs.cron")}</TableHead>
                <TableHead>{t("jobs.next_run")}</TableHead>
                <TableHead>{t("jobs.last_run")}</TableHead>
                <TableHead>{t("jobs.enabled")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("versions.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(q.data.schedules ?? []).map((s) => {
                const label = `${s.script}/${s.name}`;
                const at = { env_id: env.id, script_id: s.script_id, name: s.name };
                return (
                  <ActionRow
                    key={`${s.script_id}-${s.name}`}
                    actions={[
                      deploy && {
                        id: "run",
                        label: t("jobs.run_now"),
                        name: t("jobs.run_now_named", { name: label }),
                        icon: <Play aria-hidden />,
                        onSelect: () => run.mutate(at),
                      },
                    ]}
                    menu={[
                      deploy && {
                        id: "enabled",
                        label: s.enabled ? t("jobs.pause") : t("jobs.resume"),
                        icon: s.enabled ? <Pause aria-hidden /> : <Play aria-hidden />,
                        onSelect: () => update.mutate({ ...at, enabled: !s.enabled }),
                      },
                      copyAction("copy-name", t("menu.copy_name"), label),
                    ]}
                  >
                    <TableCell className="font-mono text-xs">{s.script}</TableCell>
                    <TableCell className="font-mono text-xs">{s.name}</TableCell>
                    <TableCell className="font-mono text-xs">
                      {s.cron} {s.timezone}
                      {s.catch_up && ` · ${t("jobs.catch_up")}`}
                    </TableCell>
                    <TableCell>
                      <When at={s.next_run_at} />
                    </TableCell>
                    <TableCell>
                      <When at={s.last_run_at} />
                    </TableCell>
                    <TableCell>
                      <Switch
                        checked={!!s.enabled}
                        disabled={!deploy}
                        aria-label={t("jobs.enable", { name: label })}
                        onCheckedChange={(enabled) => update.mutate({ ...at, enabled })}
                      />
                    </TableCell>
                  </ActionRow>
                );
              })}
            </TableBody>
          </Table>
        )}
      </CardPanel>
    </Card>
  );
}

function DeadLetters() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const [before, setBefore] = useState<number[]>([]);
  const cursor = before.at(-1);
  const q = useOpQuery<{ dead_letters?: DeadLetter[]; next?: number | null }>(
    "script_dead_letters.list",
    { env_id: env.id, limit: 50, ...(cursor ? { before: cursor } : {}) },
    { staleTime: 0 },
  );
  const done = (msg: string) => ({
    onSuccess: async () => {
      await invalidateOp(qc, "script_dead_letters.list");
      toast.success(msg);
    },
    onError: (e: unknown) => toast.error(e),
  });
  const retry = useOpMutation("script_dead_letters.retry", done(t("jobs.retried")));
  const discard = useOpMutation("script_dead_letters.discard", done(t("jobs.discarded")));
  const deploy = can(project, "scripts:deploy");
  const rows = q.data?.dead_letters ?? [];

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("jobs.dead_letters")}</CardTitle>
        <CardDescription>{t("jobs.dead_letters_body")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : !q.data ? (
          <Skeleton className="h-24 w-full" />
        ) : rows.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("jobs.no_dead_letters")}</p>
        ) : (
          <Table aria-label={t("jobs.dead_letters")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("jobs.job")}</TableHead>
                <TableHead>{t("invocations.hook")}</TableHead>
                <TableHead>{t("jobs.attempts")}</TableHead>
                <TableHead>{t("jobs.errors")}</TableHead>
                <TableHead>{t("jobs.failed_at")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("versions.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {rows.map((d) => (
                <ActionRow
                  key={d.id}
                  actions={[
                    deploy && {
                      id: "retry",
                      label: t("jobs.retry"),
                      name: t("jobs.retry_named", { id: d.id }),
                      icon: <RotateCcw aria-hidden />,
                      onSelect: () => retry.mutate({ env_id: env.id, id: d.id }),
                    },
                    deploy && {
                      id: "discard",
                      label: t("jobs.discard"),
                      name: t("jobs.discard_named", { id: d.id }),
                      icon: <Trash2 aria-hidden />,
                      destructive: true,
                      confirm: {
                        title: t("jobs.discard_title", { hook: d.hook ?? d.worker ?? "" }),
                        description: t("jobs.discard_body"),
                      },
                      onSelect: () => discard.mutate({ env_id: env.id, id: d.id }),
                    },
                  ]}
                  menu={[copyAction("copy-id", t("menu.copy_id"), String(d.id))]}
                >
                  <TableCell className="font-mono text-xs">{d.id}</TableCell>
                  <TableCell className="font-mono text-xs">{d.hook ?? d.worker}</TableCell>
                  <TableCell>
                    {d.attempts}/{d.max_attempts}
                  </TableCell>
                  <TableCell className="max-w-96">
                    <Disclosure
                      triggerClassName="min-h-6 w-fit gap-1 rounded-sm text-meta text-muted-foreground hover:text-foreground [&>svg]:size-3"
                      title={t("jobs.errors_n", { n: (d.errors ?? []).length })}
                    >
                      <Json value={d.errors ?? []} />
                    </Disclosure>
                  </TableCell>
                  <TableCell>
                    <When at={d.discarded_at ?? d.inserted_at} />
                  </TableCell>
                </ActionRow>
              ))}
            </TableBody>
          </Table>
        )}
        <div className="flex gap-2">
          <Button
            size="sm"
            variant="outline"
            disabled={before.length === 0}
            onClick={() => setBefore((b) => b.slice(0, -1))}
          >
            {t("common.previous")}
          </Button>
          <Button
            size="sm"
            variant="outline"
            disabled={!q.data?.next}
            onClick={() => q.data?.next && setBefore((b) => [...b, q.data.next as number])}
          >
            {t("common.next")}
          </Button>
        </div>
      </CardPanel>
    </Card>
  );
}
