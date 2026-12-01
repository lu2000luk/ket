// Experiment page chrome (05 §8.1 lifecycle): breadcrumb, name and hypothesis, status, the flag rule it runs on and
// its run time as meta; the lifecycle action of the current status as the one primary action (start a draft, stop
// a running one, conclude a stopped one), the others secondary; Results and Setup as link tabs.
import { createFileRoute, Link, Outlet } from "@tanstack/react-router";
import { useState } from "react";
import { ErrorFix, type FixHandlers } from "@/components/error-fix";
import { ExperimentStatus } from "@/components/experiments/results";
import { Choice } from "@/components/flags/choice";
import { SplitRuleDialog } from "@/components/flags/split-rule-dialog";
import { useApprovalSent } from "@/components/flags/use-flag";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { Page, PageHeader } from "@/components/page";
import { QueryError } from "@/components/states";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { opQuery, useOpMutation, useOpQuery } from "@/lib/api";
import { daysBetween, type Experiment, type Readout } from "@/lib/experiments";
import type { EnvFlag } from "@/lib/flags";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/experiments/$experimentId")({
  loader: ({ context, params }) =>
    context.queryClient.ensureQueryData(
      opQuery(context.api, "experiments.get", { env_id: context.env.id, id: params.experimentId }),
    ),
  component: ExperimentLayout,
});

function ExperimentLayout() {
  const { org, project, env } = Route.useRouteContext();
  const { experimentId } = Route.useParams();
  const q = useOpQuery<Experiment>("experiments.get", { env_id: env.id, id: experimentId });
  const [confirm, setConfirm] = useState<"start" | "stop" | "conclude" | null>(null);
  const base = `/${org.slug}/${project.slug}/${env.slug}/experiments`;
  const here = `${base}/${encodeURIComponent(experimentId)}`;
  const canWrite = can(project, "experiments:write");
  const ref = { env_id: env.id, id: experimentId };
  const opts = (msg: Parameters<typeof t>[0]) => ({
    onSuccess: () => {
      setConfirm(null);
      toast.success(t(msg));
    },
  });
  const start = useOpMutation("experiments.start", opts("exp.started_done"));
  // a rule that does not split blocks the start: fix it in place, then start again
  const [fixRule, setFixRule] = useState<string | null | false>(false);
  const flagKey = q.data?.flag_key ?? "";
  const flag = useOpQuery<EnvFlag>(
    "flags.get",
    { env_id: env.id, key: flagKey },
    { enabled: confirm === "start" && flagKey !== "" },
  );
  const retarget = useOpMutation("experiments.update", { onError: (err) => toast.error(err) });
  const setIcon = useOpMutation("experiments.update");
  const startFixes: FixHandlers | undefined =
    can(project, "flags:write") && flag.data
      ? {
          rule_not_split: () => setFixRule(q.data?.rule_id ?? null),
          rule_missing: () => setFixRule(null),
        }
      : undefined;
  const stop = useOpMutation("experiments.stop", opts("exp.stopped_done"));
  const restart = useOpMutation("experiments.restart", {
    ...opts("exp.restarted_done"),
    onError: (e) => toast.error(e),
  });
  const archive = useOpMutation("experiments.archive", {
    ...opts("exp.archived_done"),
    onError: (e) => toast.error(e),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const e = q.data;

  const actions =
    e && canWrite ? (
      <>
        {e.status !== "running" && e.status !== "archived" && (
          <Button variant="ghost" loading={archive.isPending} onClick={() => archive.mutate(ref)}>
            {t("exp.archive")}
          </Button>
        )}
        {(e.status === "stopped" || e.status === "concluded") && (
          <Button variant="outline" loading={restart.isPending} onClick={() => restart.mutate(ref)}>
            {t("exp.restart")}
          </Button>
        )}
        {e.status === "draft" && (
          <Button onClick={() => setConfirm("start")}>{t("exp.start")}</Button>
        )}
        {e.status === "running" && (
          <>
            <Button variant="outline" onClick={() => setConfirm("stop")}>
              {t("exp.stop")}
            </Button>
            <Button onClick={() => setConfirm("conclude")}>{t("exp.conclude")}</Button>
          </>
        )}
        {e.status === "stopped" && (
          <Button onClick={() => setConfirm("conclude")}>{t("exp.conclude")}</Button>
        )}
      </>
    ) : undefined;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("exp.title"), href: base },
          { label: e?.name ?? experimentId, icon: e?.icon, kind: "experiment" },
        ]}
        icon={
          e && (
            <EntityIconButton
              icon={e.icon}
              kind="experiment"
              disabled={!canWrite}
              onChange={(icon) => setIcon.mutateAsync({ ...ref, icon })}
            />
          )
        }
        title={e ? e.name : <Skeleton className="h-7 w-64" />}
        description={e?.hypothesis ?? undefined}
        meta={
          e && (
            <>
              <ExperimentStatus status={e.status} />
              <code className="text-mono text-foreground">{e.key}</code>
              {e.flag_key && (
                <Link
                  to={
                    `/${org.slug}/${project.slug}/${env.slug}/flags/${encodeURIComponent(e.flag_key)}` as "/"
                  }
                  className="text-mono hover:text-foreground hover:underline"
                >
                  {e.flag_key} · {e.rule_id}
                </Link>
              )}
              {e.started_at && (
                <time dateTime={e.started_at} title={formatDateTime(e.started_at)}>
                  {t("exp.started_ago", { when: formatAgo(e.started_at) })}
                </time>
              )}
              {e.started_at && (
                <span className="tabular-nums">
                  {t("exp.days_running", { n: daysBetween(e.started_at, e.stopped_at) })}
                </span>
              )}
            </>
          )
        }
        actions={actions}
        tabs={[
          { label: t("exp.tab_results"), href: here, exact: true },
          { label: t("exp.tab_setup"), href: `${here}/setup` },
        ]}
      />
      {e ? <Outlet /> : <Skeleton className="h-64 w-full" />}
      {e && confirm === "start" && (
        <Confirm
          title={t("exp.start_title", { name: e.name })}
          body={t("exp.start_body", { flag: e.flag_key ?? "", rule: e.rule_id })}
          action={t("exp.start")}
          pending={start.isPending}
          error={start.error}
          fixes={startFixes}
          onConfirm={() => start.mutate(ref)}
          onClose={() => setConfirm(null)}
        />
      )}
      {e && fixRule !== false && flag.data && (
        <SplitRuleDialog
          flag={flag.data}
          ruleId={fixRule}
          onClose={() => setFixRule(false)}
          onSaved={(id) => {
            start.reset();
            if (id !== e.rule_id) retarget.mutate({ ...ref, rule_id: id });
          }}
        />
      )}
      {e && confirm === "stop" && (
        <Confirm
          title={t("exp.stop_title", { name: e.name })}
          body={t("exp.stop_body")}
          action={t("exp.stop")}
          destructive
          pending={stop.isPending}
          error={stop.error}
          onConfirm={() => stop.mutate(ref)}
          onClose={() => setConfirm(null)}
        />
      )}
      {e && confirm === "conclude" && <Conclude experiment={e} onClose={() => setConfirm(null)} />}
    </Page>
  );
}

function Confirm({
  title,
  body,
  action,
  destructive,
  pending,
  error,
  fixes,
  onConfirm,
  onClose,
}: {
  title: string;
  body: string;
  action: string;
  destructive?: boolean;
  pending: boolean;
  error: Error | null;
  fixes?: FixHandlers;
  onConfirm: () => void;
  onClose: () => void;
}) {
  return (
    <AlertDialog open onOpenChange={(o) => !o && onClose()}>
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle>{title}</AlertDialogTitle>
          <AlertDialogDescription>{body}</AlertDialogDescription>
        </AlertDialogHeader>
        {error && <ErrorFix className="px-6" error={error} fixes={fixes} />}
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant={destructive ? "destructive" : "default"}
            loading={pending}
            onClick={onConfirm}
          >
            {action}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}

/** Ship a variant: the readout's recommendation preselected; optionally make the rule serve it to everyone. */
function Conclude({ experiment: e, onClose }: { experiment: Experiment; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  // shipping is a flag change: it needs flags:write and, in a protected env, a second member's approval
  const canShip = can(project, "flags:write");
  const sent = useApprovalSent();
  const readout = useOpQuery<Readout>("experiments.readout", { env_id: env.id, id: e.key });
  const flag = useOpQuery<EnvFlag>(
    "flags.get",
    { env_id: env.id, key: e.flag_key ?? "" },
    { enabled: !!e.flag_key },
  );
  const variants = flag.data?.variants.map((v) => v.key) ?? [e.control_variant];
  const [variant, setVariant] = useState<string | null>(null);
  const [apply, setApply] = useState(canShip);
  const [comment, setComment] = useState("");
  const chosen = variant ?? readout.data?.recommended_variant ?? e.control_variant;
  const conclude = useOpMutation("experiments.conclude", {
    onSuccess: () => {
      toast.success(t("exp.concluded_done", { variant: chosen }));
      onClose();
    },
    onError: (err) => sent(err, onClose),
  });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-md">
        <DialogHeader>
          <DialogTitle>{t("exp.conclude_title", { name: e.name })}</DialogTitle>
          <DialogDescription>
            {readout.data?.recommended_variant
              ? t("exp.conclude_recommended", { variant: readout.data.recommended_variant })
              : t("exp.conclude_body")}
          </DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("exp.ship_variant")}</FieldLabel>
            <Choice
              label={t("exp.ship_variant")}
              value={chosen}
              options={variants.map((v) => [
                v,
                v === e.control_variant ? `${v} (${t("exp.control_short")})` : v,
              ])}
              onChange={setVariant}
            />
          </Field>
          <Label className="flex items-start gap-3">
            <Switch checked={apply} onCheckedChange={setApply} disabled={!canShip} />
            <span className="flex flex-col">
              <span>{t("exp.apply_flag")}</span>
              <span className="font-normal text-meta text-muted-foreground">
                {canShip
                  ? t("exp.apply_flag_help", { flag: e.flag_key ?? "", rule: e.rule_id })
                  : t("exp.apply_flag_denied")}
              </span>
            </span>
          </Label>
          <Field>
            <FieldLabel>
              {t("flags.comment")}{" "}
              <span className="text-muted-foreground">{t("flags.optional")}</span>
            </FieldLabel>
            <Textarea rows={2} value={comment} onChange={(ev) => setComment(ev.target.value)} />
          </Field>
          {conclude.isError && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(conclude.error)}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            loading={conclude.isPending}
            onClick={() =>
              conclude.mutate({
                env_id: env.id,
                id: e.key,
                variant: chosen,
                apply_flag: apply,
                ...(comment.trim() ? { comment: comment.trim() } : {}),
              })
            }
          >
            {t("exp.conclude_ship", { variant: chosen })}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
