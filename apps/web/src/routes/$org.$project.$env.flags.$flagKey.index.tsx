// Targeting of a flag in this env (05 §2.1 flag_env_states, §4.4), laid out in evaluation order: prerequisites,
// individual targets, KEX rules, the default rule, then the off variant, bucketing and switches. Edits are a draft
// until "Review and save": the review is `flags.dry_run`, the save `flags.update` with the changed fields only (a
// protected env turns it into an approval request). The sidebar holds the facts of this env and what moves the flag
// without an edit: gradual rollouts (05 §5.1–5.2), scheduled changes (§5.3) and the experiments on its rules (§8).
import { createFileRoute, Link, useBlocker } from "@tanstack/react-router";
import { CalendarClock, FlaskConical, Plus, TrendingUp } from "lucide-react";
import { type ReactNode, useCallback, useEffect, useState } from "react";
import { Choice } from "@/components/flags/choice";
import { PrereqEditor } from "@/components/flags/prereq-editor";
import { ReviewDialog } from "@/components/flags/review-dialog";
import {
  HaltBanner,
  livePlan,
  PlanItem,
  RolloutDialog,
  type RolloutPlan,
  useRolloutPlans,
} from "@/components/flags/rollouts";
import { RuleEditor } from "@/components/flags/rule-editor";
import { ScheduleDialog, type ScheduledChange, ScheduledItem } from "@/components/flags/scheduled";
import { ServeEditor, serveValid } from "@/components/flags/serve-editor";
import { inlineCount, MAX_INLINE, TargetsEditor } from "@/components/flags/targets-editor";
import { useApprovalSent, useFlag } from "@/components/flags/use-flag";
import { EntityIcon } from "@/components/icons/entity-icon";
import { Panel, Section } from "@/components/page";
import { ListSkeleton } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertAction, AlertDescription, AlertTitle } from "@/components/ui/alert";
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
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Experiment } from "@/lib/experiments";
import {
  describeServe,
  type EnvFlag,
  type EnvState,
  editableState,
  formatPercent,
  ruleServe,
  statePatch,
} from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can, envSwitch } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/")({
  component: Targeting,
});

const BUCKETS = ["user", "anonymous", "usr", "attr"] as const;
const SWITCHES: [keyof EnvState, MessageKey, MessageKey][] = [
  ["track_exposures", "flags.track_exposures", "flags.track_exposures_help"],
  ["allow_user_overrides", "flags.allow_user_overrides", "flags.allow_user_overrides_help"],
  ["allow_script_control", "flags.allow_script_control", "flags.allow_script_control_help"],
  ["hook_enabled", "flags.hook_enabled", "flags.hook_enabled_help"],
];

function Targeting() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  return <Editor key={`${env.id}/${flagKey}`} flag={f} />;
}

function Editor({ flag: f }: { flag: EnvFlag }) {
  const { project, env } = Route.useRouteContext();
  const [draft, setDraft] = useState<EnvState>(() => editableState(f));
  const [base, setBase] = useState(f);
  const [invalid, setInvalid] = useState<Record<string, boolean>>({});
  const [review, setReview] = useState(false);
  const canWrite = can(project, "flags:write") && !f.archived_at;

  const patch = statePatch(base, draft);
  const dirty = Object.keys(patch).length > 0;
  const stale = base.version !== f.version;

  // Puts the draft's edits on top of the newer `f` (only the fields this draft changed are carried over).
  const rebase = useCallback(() => {
    setDraft({ ...editableState(f), ...statePatch(base, draft) });
    setBase(f);
  }, [f, base, draft]);

  // A newer version from elsewhere: rebase silently when the draft is clean or only `enabled` changed (the kill
  // switch bumps the version); otherwise keep the draft and ask.
  useEffect(() => {
    if (f.version === base.version) return;
    const clean = Object.keys(statePatch(base, draft)).length === 0;
    const sameState = Object.keys(statePatch(f, editableState(base))).length === 0;
    if (clean || sameState) rebase();
  }, [f, base, draft, rebase]);

  const flags = useOpQuery<{ flags: EnvFlag[] }>("flags.list", { env_id: env.id, limit: 200 });
  const sent = useApprovalSent();
  const update = useOpMutation<EnvFlag>("flags.update", {
    onSuccess: (saved) => {
      setReview(false);
      setBase(saved);
      setDraft(editableState(saved));
      toast.success(t("flags.saved", { env: env.name }));
    },
    // a protected env stores the save as a request for a second member (05 §18)
    onError: (e) =>
      sent(e, () => {
        setReview(false);
        setDraft(editableState(base));
      }),
  });

  const blocker = useBlocker({
    shouldBlockFn: () => dirty && canWrite && !update.isPending,
    enableBeforeUnload: () => dirty && canWrite,
    withResolver: true,
  });

  const onValidity = useCallback(
    (id: string, ok: boolean) => setInvalid((m) => (m[id] === !ok ? m : { ...m, [id]: !ok })),
    [],
  );
  const set = <K extends keyof EnvState>(k: K, v: EnvState[K]) =>
    setDraft((d) => ({ ...d, [k]: v }));

  const variants = f.variants.map((v) => v.key);
  const bucketKind = draft.bucket_by.startsWith("attr:") ? "attr" : draft.bucket_by;
  const problems = [
    stale && t("flags.problem_stale"),
    Object.values(invalid).some(Boolean) && t("flags.problem_expr"),
    !draft.rules.every((r) => serveValid(ruleServe(r))) && t("flags.problem_rule_serve"),
    !serveValid(draft.default_serve) && t("flags.problem_default"),
    inlineCount(draft.targets) > MAX_INLINE && t("flags.problem_targets"),
    draft.prerequisites.some((p) => !p.flag || p.variants.length === 0) &&
      t("flags.problem_prereq"),
    draft.bucket_by === "attr:" && t("flags.problem_bucket"),
  ].filter(Boolean) as string[];

  const plans = useRolloutPlans(env.id, f.key);
  const planList = plans.data?.plans ?? [];
  const experiments = useOpQuery<{ experiments: Experiment[] }>("experiments.list", {
    env_id: env.id,
    limit: 100,
  });
  const bound = (experiments.data?.experiments ?? []).filter(
    (e) => e.flag_key === f.key && e.status !== "archived",
  );
  const marker = (ruleId: string) => {
    const exp = bound.find((e) => e.rule_id === ruleId && e.status === "running");
    const plan = planList.find((p) => p.rule_id === ruleId && livePlan(p));
    if (!exp && !plan) return null;
    return (
      <>
        {exp && <StatusBadge tone="brand" label={t("flags.rule_experiment", { name: exp.name })} />}
        {plan && (
          <StatusBadge
            status={plan.status === "active" ? "running" : plan.status}
            label={t("flags.rule_rollout", {
              status: t(`flags.plan_${plan.status}` as MessageKey),
              percent: formatPercent(plan.applied_rollout ?? 0),
            })}
          />
        )}
      </>
    );
  };
  const defaultMarker = marker("$default");

  return (
    <div className="grid min-w-0 items-start gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
      <fieldset disabled={!canWrite} className="flex min-w-0 flex-col gap-8">
        <legend className="sr-only">{t("flags.tab_targeting")}</legend>
        {(stale || !f.enabled || planList.some((p) => p.status === "halted")) && (
          <div className="flex flex-col gap-3">
            <HaltBanner plans={planList} rules={f.rules} envId={env.id} canWrite={canWrite} />
            {stale && (
              <Alert variant="warning">
                <AlertTitle>{t("flags.stale_title")}</AlertTitle>
                <AlertDescription>{t("flags.stale_body", { n: f.version })}</AlertDescription>
                <AlertAction>
                  <Button size="sm" onClick={rebase}>
                    {t("flags.stale_keep")}
                  </Button>
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={() => {
                      setBase(f);
                      setDraft(editableState(f));
                    }}
                  >
                    {t("flags.stale_reload")}
                  </Button>
                </AlertAction>
              </Alert>
            )}
            {!f.enabled && (
              <Alert variant="info">
                <AlertTitle>{t("flags.disabled_title", { env: env.name })}</AlertTitle>
                <AlertDescription>
                  {t("flags.disabled_body", { variant: draft.off_variant })}
                </AlertDescription>
              </Alert>
            )}
          </div>
        )}

        <Section
          title={<Step n={1}>{t("flags.prereqs")}</Step>}
          description={t("flags.prereqs_help")}
          bordered
        >
          <div className="p-4">
            <PrereqEditor
              flagKey={f.key}
              flags={flags.data?.flags ?? []}
              value={draft.prerequisites}
              onChange={(p) => set("prerequisites", p)}
            />
          </div>
        </Section>

        <Section
          title={<Step n={2}>{t("flags.targets")}</Step>}
          description={t("flags.targets_help")}
          bordered
        >
          <div className="p-4">
            <TargetsEditor
              envId={env.id}
              flagKey={f.key}
              variants={variants}
              targets={draft.targets}
              onChange={(v) => set("targets", v)}
              uploadDisabled={dirty || !canWrite}
            />
          </div>
        </Section>

        <Section title={<Step n={3}>{t("flags.rules")}</Step>} description={t("flags.rules_help")}>
          <RuleEditor
            projectId={project.id}
            rules={draft.rules}
            variants={variants}
            compiled={Object.fromEntries(f.rules.map((r) => [r.id ?? "", r]))}
            onChange={(r) => set("rules", r)}
            onValidity={onValidity}
            marker={marker}
          />
        </Section>

        <Section
          title={<Step n={4}>{t("flags.default_rule")}</Step>}
          description={t("flags.default_rule_help")}
          bordered
        >
          <div className="flex flex-col gap-3 p-4">
            {defaultMarker && <div className="flex flex-wrap gap-2">{defaultMarker}</div>}
            <ServeEditor
              label={t("flags.default_rule")}
              variants={variants}
              value={draft.default_serve}
              onChange={(s) => set("default_serve", s)}
            />
          </div>
        </Section>

        <Section title={t("flags.off_variant")} description={t("flags.off_variant_help")} bordered>
          <div className="p-4">
            <Choice
              label={t("flags.off_variant")}
              className="max-w-xs"
              value={draft.off_variant}
              options={variants.map((v) => [v, v])}
              onChange={(v) => set("off_variant", v)}
            />
          </div>
        </Section>

        <Section
          title={t("flags.evaluation")}
          description={
            f.locality === "server"
              ? t("flags.locality_server_help")
              : t("flags.locality_local_help")
          }
          bordered
        >
          <div className="flex flex-col divide-y">
            <div className="flex flex-wrap items-center gap-3 p-4">
              <span className="w-40 font-medium text-body">{t("flags.bucket_by")}</span>
              <Choice
                label={t("flags.bucket_by")}
                className="max-w-xs"
                value={bucketKind}
                options={BUCKETS.map((b) => [b, t(`flags.bucket_${b}` as MessageKey)])}
                onChange={(b) => set("bucket_by", b === "attr" ? "attr:" : b)}
              />
              {bucketKind === "attr" && (
                <Input
                  aria-label={t("flags.bucket_attr_path")}
                  className="max-w-xs font-mono"
                  placeholder="group.company.id"
                  value={draft.bucket_by.slice(5)}
                  onChange={(e) => set("bucket_by", `attr:${e.target.value.trim()}`)}
                />
              )}
            </div>
            {SWITCHES.map(([k, label, help]) => (
              <Label key={k} className="flex items-start justify-between gap-4 p-4">
                <span className="flex flex-col gap-0.5">
                  <span className="font-medium">{t(label)}</span>
                  <span className="font-normal text-meta text-muted-foreground">{t(help)}</span>
                </span>
                <Switch checked={draft[k] === true} onCheckedChange={(c) => set(k, c as never)} />
              </Label>
            ))}
          </div>
        </Section>

        {dirty && canWrite && (
          <section
            aria-label={t("flags.unsaved")}
            className="sticky bottom-4 z-10 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border bg-popover px-4 py-3 shadow-float transition-[opacity,translate] duration-200 ease-out starting:translate-y-2 starting:opacity-0 motion-reduce:transition-opacity"
          >
            <span className="min-w-0 break-words font-medium text-sm">
              {t("flags.unsaved_fields", { fields: Object.keys(patch).join(", ") })}
            </span>
            {problems.length > 0 && (
              <span role="alert" className="text-destructive-foreground text-sm">
                {problems.join(" · ")}
              </span>
            )}
            <div className="ms-auto flex shrink-0 gap-2">
              <Button variant="outline" onClick={() => setDraft(editableState(base))}>
                {t("flags.discard")}
              </Button>
              <Button disabled={problems.length > 0} onClick={() => setReview(true)}>
                {t("flags.review_save")}
              </Button>
            </div>
          </section>
        )}
      </fieldset>
      {/* below lg the side panels (rollouts, scheduled changes) go above the long editor, two columns from md */}
      <aside
        aria-label={t("flags.facts")}
        className="flex min-w-0 flex-col gap-4 max-lg:order-first md:max-lg:grid md:max-lg:grid-cols-2 md:max-lg:items-start lg:sticky lg:top-6"
      >
        <Facts flag={f} />
        <RolloutsPanel plans={planList} loading={plans.isPending} flag={f} canWrite={canWrite} />
        <ScheduledPanel flag={f} canWrite={canWrite} />
        <ExperimentsPanel
          experiments={bound}
          flagKey={f.key}
          canCreate={can(project, "experiments:write")}
        />
      </aside>
      <ReviewDialog
        open={review}
        onOpenChange={(o) => {
          setReview(o);
          if (!o) update.reset();
        }}
        title={t("flags.review_title", { key: f.key, env: env.name })}
        envId={env.id}
        envName={env.name}
        production={envSwitch(env, "confirm_changes")}
        flagKey={f.key}
        preview={{ changes: patch }}
        confirmLabel={t("flags.save_to", { env: env.name })}
        onConfirm={() =>
          update.mutate({ env_id: env.id, key: f.key, expected_version: base.version, ...patch })
        }
        pending={update.isPending}
        error={update.error}
      />
      <AlertDialog
        open={blocker.status === "blocked"}
        onOpenChange={(o) => !o && blocker.reset?.()}
      >
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.leave_title")}</AlertDialogTitle>
            <AlertDialogDescription>{t("flags.leave_body")}</AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("flags.leave_stay")}
            </AlertDialogClose>
            <Button variant="destructive" onClick={() => blocker.proceed?.()}>
              {t("flags.leave_confirm")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}

function Step({ n, children }: { n: number; children: ReactNode }) {
  return (
    <span className="flex items-center gap-2">
      <span
        aria-hidden
        className="flex size-5 items-center justify-center rounded-sm border text-micro text-muted-foreground tabular-nums"
      >
        {n}
      </span>
      {children}
    </span>
  );
}

/** A titled sidebar panel: an icon, the title, one ghost action, then its rows. */
function SidePanel({
  icon,
  title,
  action,
  children,
}: {
  icon: ReactNode;
  title: string;
  action?: ReactNode;
  children: ReactNode;
}) {
  return (
    <Panel>
      <section aria-label={title} className="flex flex-col">
        <div className="flex h-11 items-center gap-2 border-b ps-3 pe-2">
          <span aria-hidden className="text-muted-foreground [&_svg]:size-4">
            {icon}
          </span>
          <h2 className="min-w-0 flex-1 truncate text-section">{title}</h2>
          {action}
        </div>
        {children}
      </section>
    </Panel>
  );
}

const Empty = ({ children }: { children: ReactNode }) => (
  <p className="p-3 text-meta text-muted-foreground">{children}</p>
);

function Facts({ flag: f }: { flag: EnvFlag }) {
  const { env } = Route.useRouteContext();
  const rows: [string, ReactNode][] = [
    [
      t("flags.status"),
      <StatusBadge
        key="s"
        tone={f.enabled ? "success" : "neutral"}
        label={f.enabled ? t("flags.on") : t("flags.off")}
      />,
    ],
    [
      t("flags.serving"),
      <span key="v" className="text-mono" title={describeServe(f.default_serve)}>
        {f.enabled ? describeServe(f.default_serve) : f.off_variant}
      </span>,
    ],
    [t("flags.rules"), f.rules.length],
    [t("flags.targets"), inlineCount(f.targets)],
    [t("flags.prereqs"), f.prerequisites.length],
    [t("flags.variants"), f.variants.length],
    [
      t("flags.updated"),
      f.updated_at ? (
        <time key="u" dateTime={f.updated_at} title={formatDateTime(f.updated_at)}>
          {formatAgo(f.updated_at)}
        </time>
      ) : (
        "—"
      ),
    ],
  ];
  return (
    <Panel>
      <section aria-label={t("flags.in_env", { env: env.name })} className="flex flex-col">
        <h2 className="flex h-11 items-center border-b px-3 text-section">
          {t("flags.in_env", { env: env.name })}
        </h2>
        <dl className="grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-2 p-3 text-body">
          {rows.map(([k, v]) => (
            <div key={k} className="contents">
              <dt className="text-muted-foreground">{k}</dt>
              <dd className="min-w-0 truncate text-end tabular-nums">{v}</dd>
            </div>
          ))}
        </dl>
      </section>
    </Panel>
  );
}

function RolloutsPanel({
  plans,
  loading,
  flag: f,
  canWrite,
}: {
  plans: RolloutPlan[];
  loading: boolean;
  flag: EnvFlag;
  canWrite: boolean;
}) {
  const { project, env } = Route.useRouteContext();
  const [open, setOpen] = useState(false);
  const live = plans.filter(livePlan);
  const done = plans.filter((p) => !livePlan(p)).slice(0, 2);
  return (
    <SidePanel
      icon={<TrendingUp />}
      title={t("flags.rollouts")}
      action={
        canWrite && (
          <Button size="xs" variant="ghost" onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("flags.rollout_add")}
          </Button>
        )
      }
    >
      {loading ? (
        <div className="p-3">
          <ListSkeleton rows={2} />
        </div>
      ) : live.length + done.length === 0 ? (
        <Empty>{t("flags.rollouts_none")}</Empty>
      ) : (
        <ul className="flex flex-col divide-y">
          {[...live, ...done].map((p) => (
            <PlanItem key={p.id} plan={p} rules={f.rules} envId={env.id} canWrite={canWrite} />
          ))}
        </ul>
      )}
      {open && (
        <RolloutDialog
          open
          onOpenChange={setOpen}
          envId={env.id}
          projectId={project.id}
          timeZone={project.timezone}
          flagKey={f.key}
          rules={f.rules}
        />
      )}
    </SidePanel>
  );
}

function ScheduledPanel({ flag: f, canWrite }: { flag: EnvFlag; canWrite: boolean }) {
  const { env } = Route.useRouteContext();
  const [open, setOpen] = useState(false);
  const q = useOpQuery<{ scheduled_changes: ScheduledChange[] }>("flags.list_scheduled_changes", {
    env_id: env.id,
    key: f.key,
    limit: 20,
  });
  const all = q.data?.scheduled_changes ?? [];
  const shown = [
    ...all.filter((c) => c.status === "pending"),
    ...all.filter((c) => c.status === "failed").slice(0, 2),
  ];
  return (
    <SidePanel
      icon={<CalendarClock />}
      title={t("flags.scheduled")}
      action={
        canWrite && (
          <Button size="xs" variant="ghost" onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("flags.sched_add")}
          </Button>
        )
      }
    >
      {q.isPending ? (
        <div className="p-3">
          <ListSkeleton rows={2} />
        </div>
      ) : q.isError ? (
        <Empty>{t("flags.sched_unavailable")}</Empty>
      ) : shown.length === 0 ? (
        <Empty>{t("flags.sched_none")}</Empty>
      ) : (
        <ul className="flex flex-col divide-y">
          {shown.map((c) => (
            <ScheduledItem key={c.id} change={c} envId={env.id} canWrite={canWrite} />
          ))}
        </ul>
      )}
      {open && (
        <ScheduleDialog
          open
          onOpenChange={setOpen}
          envId={env.id}
          envName={env.name}
          flagKey={f.key}
          variants={f.variants.map((v) => v.key)}
          enabled={f.enabled}
        />
      )}
    </SidePanel>
  );
}

function ExperimentsPanel({
  experiments,
  flagKey,
  canCreate,
}: {
  experiments: Experiment[];
  flagKey: string;
  canCreate: boolean;
}) {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}/experiments`;
  return (
    <SidePanel
      icon={<FlaskConical />}
      title={t("flags.experiments")}
      action={
        canCreate && (
          <Button
            size="xs"
            variant="ghost"
            render={<Link to={`${base}/new` as "/"} search={{ flag: flagKey } as never} />}
          >
            <Plus aria-hidden />
            {t("flags.experiment_add")}
          </Button>
        )
      }
    >
      {experiments.length === 0 ? (
        <Empty>{t("flags.experiments_none")}</Empty>
      ) : (
        <ul className="flex flex-col divide-y">
          {experiments.map((e) => (
            <li key={e.id}>
              <Link
                to={`${base}/${encodeURIComponent(e.key)}` as "/"}
                className="flex min-w-0 items-center gap-2 p-3 outline-none hover:bg-muted/60 focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
              >
                <EntityIcon icon={e.icon} kind="experiment" />
                <span className="min-w-0 flex-1 truncate font-medium text-body">{e.name}</span>
                <code className="text-mono text-muted-foreground">{e.rule_id}</code>
                <StatusBadge status={e.status} label={t(`exp.status_${e.status}` as MessageKey)} />
              </Link>
            </li>
          ))}
        </ul>
      )}
    </SidePanel>
  );
}
