// A project's repository moving between Ket and a forge, with its history (14 §7.6): what the move would do (a dry run,
// thrown away when an answer changes), the move itself behind a confirmation, and its steps while it runs.

import { useQueryClient } from "@tanstack/react-query";
import {
  Check,
  Circle,
  CircleAlert,
  LoaderCircle,
  type LucideIcon,
  Minus,
  TriangleAlert,
} from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { ChoiceField, EnvLink, useScope } from "@/components/scripts/parts";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Progress } from "@/components/ui/progress";
import { Switch } from "@/components/ui/switch";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import {
  type GitSource,
  type MapRow,
  type Move,
  type MoveOutput,
  type MovePlan,
  moving,
} from "@/lib/forges";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { BranchMap, cleanMap } from "./branch-map";
import { RepoFields, type RepoRef } from "./pickers";

// --- progress -----------------------------------------------------------------------------------------------------

type Step = NonNullable<Move["steps"]>[number];

const POLL_MS = 1500;

/** The steps a finished move left to be done by hand. */
export const leftOver = (m: Move | null | undefined) =>
  m?.status === "done" ? (m.steps ?? []).filter((s) => s.status === "warning") : [];

const stateLabel = (m: Move) =>
  t(`move.state_${m.direction}_${m.status}` as MessageKey, { repository: m.repository ?? "" });

/** The project's last move, polled while it runs. When it ends, the source is read again and a toast says how. */
export function useMove() {
  const { project } = useScope();
  const qc = useQueryClient();
  const q = useOpQuery<MoveOutput>(
    "git_source.migration_status",
    { project_id: project.id },
    { refetchInterval: (r) => (moving(r.state.data?.migration) ? POLL_MS : false) },
  );
  const move = q.data?.migration ?? null;
  const live = moving(move);
  const was = useRef(live);
  useEffect(() => {
    if (was.current && !live && move) {
      void invalidateOp(qc, "git_source.get");
      const left = leftOver(move).map((s) => t(`move.step_${s.key}` as MessageKey));
      if (move.status === "failed") toast.error(new Error(move.error ?? ""), stateLabel(move));
      else if (left.length)
        toast.warning(stateLabel(move), t("move.left", { steps: left.join(", ") }));
      else toast.success(stateLabel(move));
    }
    was.current = live;
  }, [live, move, qc]);
  return { move, live, isPending: q.isPending };
}

const STEP_ICON: Record<string, [LucideIcon, string]> = {
  pending: [Circle, "text-gray-600"],
  running: [LoaderCircle, "animate-spin text-info motion-reduce:animate-none"],
  done: [Check, "text-success-foreground"],
  skipped: [Minus, "text-gray-600"],
  warning: [TriangleAlert, "text-warning-foreground"],
  failed: [CircleAlert, "text-destructive-foreground"],
};

function StepRow({ step }: { step: Step }) {
  const status = step.status ?? "pending";
  const [Icon, tone] = STEP_ICON[status] ?? STEP_ICON.pending;
  return (
    <li className="flex min-h-7 items-start gap-2.5 text-body" data-status={status}>
      {/* the icon changes in place: a new one pops in, nothing around it moves */}
      <span
        key={status}
        className="mt-0.5 flex size-4 shrink-0 items-center justify-center transition-[scale,opacity] spring-bouncy starting:scale-50 starting:opacity-0"
      >
        <Icon aria-hidden className={cn("size-3.5", tone)} />
      </span>
      <span className="min-w-0">
        <span className={cn(status === "pending" && "text-muted-foreground")}>
          {t(`move.step_${step.key}` as MessageKey)}
        </span>
        <span className="sr-only">: {t(`move.status_${status}` as MessageKey)}</span>
        {step.detail && (
          <span className="block break-words text-meta text-muted-foreground">{step.detail}</span>
        )}
      </span>
    </li>
  );
}

/** The steps of a move, live while it runs. */
export function MoveProgress({ move, action }: { move: Move; action?: React.ReactNode }) {
  const total = move.refs_total ?? 0;
  const done = move.refs_done ?? 0;
  const live = moving(move);
  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-center gap-x-3 gap-y-2">
        <StatusBadge status={move.status} label={stateLabel(move)} />
        {total > 0 && (
          <span className="text-meta text-muted-foreground tabular-nums">
            {t("move.refs", { done: formatNumber(done), total: formatNumber(total) })}
          </span>
        )}
        {action && <span className="ms-auto flex items-center gap-2">{action}</span>}
      </div>
      <Progress
        value={total ? Math.round((done / total) * 100) : move.status === "done" ? 100 : 0}
        aria-label={t("move.progress")}
      />
      <ol className="flex flex-col gap-1.5" aria-label={t("move.steps")} aria-live="polite">
        {(move.steps ?? []).map((s) => (
          <StepRow key={s.key} step={s} />
        ))}
      </ol>
      {live && <p className="text-meta text-muted-foreground">{t("move.frozen")}</p>}
      {move.error && (
        <Alert variant="error">
          <CircleAlert aria-hidden />
          <AlertTitle>{t("move.failed")}</AlertTitle>
          <AlertDescription className="[overflow-wrap:anywhere]">{move.error}</AlertDescription>
        </Alert>
      )}
    </div>
  );
}

// --- the dry run --------------------------------------------------------------------------------------------------

function Plan({ plan, direction }: { plan: MovePlan; direction: "to_forge" | "to_ket" }) {
  const refs = plan.refs ?? [];
  const tags = refs.filter((r) => r.ref?.startsWith("refs/tags/")).length;
  const total = plan.refs_total ?? refs.length;
  const blocked = (plan.blockers ?? []).length > 0;
  return (
    <section
      aria-label={t("move.plan")}
      className="flex flex-col gap-3 transition-[opacity,translate] spring-gentle starting:translate-y-1 starting:opacity-0"
    >
      {(plan.blockers ?? []).map((b) => (
        <Alert key={b.reason} variant="error">
          <CircleAlert aria-hidden />
          <AlertDescription className="text-foreground">
            {/* the server names Ops and parameters; here the switch and the page are at hand */}
            {b.reason === "first_commit"
              ? t("move.first_commit", { repository: plan.repository ?? "" })
              : b.message?.replace(/ \([a-z_]+\.[a-z_]+\)/, "")}
            {b.reason === "pending_deploy_requests" && (
              <EnvLink to="/deploy-requests" className="w-fit underline underline-offset-4">
                {t("move.open_requests")}
              </EnvLink>
            )}
          </AlertDescription>
        </Alert>
      ))}
      {!blocked && (
        <p className="text-body tabular-nums">
          {t(plan.objects == null ? "move.plan_refs" : "move.plan_objects", {
            branches: formatNumber(total - tags),
            tags: formatNumber(tags),
            objects: formatNumber(plan.objects ?? 0),
          })}
        </p>
      )}
      <ul
        aria-label={t("move.refs_list")}
        className="max-h-52 overflow-auto rounded-lg border font-mono text-mono"
      >
        {refs.map((r) => (
          <li
            key={r.ref}
            className="flex min-h-8 items-center gap-3 border-b px-3 py-1 last:border-b-0"
          >
            <span className="min-w-0 truncate" title={r.ref}>
              {r.ref?.replace("refs/tags/", "")}
            </span>
            {r.forge && r.forge !== r.ref && (
              <span className="min-w-0 truncate text-muted-foreground" title={r.forge}>
                {direction === "to_forge" ? "→" : "←"} {r.forge}
              </span>
            )}
            <span className="ms-auto shrink-0 text-gray-600">{shortSha(r.sha)}</span>
            <span
              className={cn(
                "w-20 shrink-0 text-end font-sans text-meta",
                r.status === "unmapped" ? "text-destructive-foreground" : "text-muted-foreground",
              )}
            >
              {t(`move.ref_${r.status}` as MessageKey)}
            </span>
          </li>
        ))}
        {total > refs.length && (
          <li className="px-3 py-1.5 font-sans text-meta text-muted-foreground">
            {t("move.refs_more", { n: formatNumber(total - refs.length) })}
          </li>
        )}
      </ul>
      {plan.aside && (
        <p className="text-meta text-muted-foreground">
          {t("move.aside", { from: plan.aside.from ?? "", to: plan.aside.to ?? "" })}
        </p>
      )}
    </section>
  );
}

function SwitchRow({
  checked,
  onChange,
  label,
  help,
}: {
  checked: boolean;
  onChange: (on: boolean) => void;
  label: string;
  help?: string;
}) {
  return (
    <Field className="flex-row items-start gap-3">
      <Switch aria-label={label} checked={checked} onCheckedChange={onChange} />
      <span className="flex flex-col gap-1">
        <FieldLabel>{label}</FieldLabel>
        {help && <FieldDescription>{help}</FieldDescription>}
      </span>
    </Field>
  );
}

const REASONS = (plan: MovePlan | null | undefined) =>
  new Set((plan?.blockers ?? []).map((b) => b.reason));

// --- Ket -> forge -------------------------------------------------------------------------------------------------

/** Connect a repository: push Ket's history to an empty one, or use one that already holds the scripts. */
export function ConnectDialog({
  source,
  onClose,
}: {
  source: GitSource | null;
  onClose: () => void;
}) {
  const { project } = useScope();
  const [repo, setRepo] = useState<RepoRef>({
    integration: source?.integration_id ?? null,
    repository: source?.repository ?? null,
  });
  const [how, setHow] = useState<"move" | "use">("move");
  const [map, setMap] = useState<MapRow[]>([]);
  const [prefix, setPrefix] = useState("");
  const [protect, setProtect] = useState(false);
  const [force, setForce] = useState(false);
  const [asking, setAsking] = useState(false);
  const move = useOpMutation<MoveOutput>("git_source.migrate_to_forge", {
    onSuccess: (r) => {
      if (r.migration) onClose();
    },
  });
  const use = useOpMutation("git_source.update", {
    onSuccess: () => {
      toast.success(t("forge.connected", { repository: repo.repository ?? "" }));
      onClose();
    },
  });
  // an answer changed: what the dry run found no longer holds
  const change = (set: () => void) => {
    set();
    move.reset();
    use.reset();
  };
  const ready = !!repo.integration && !!repo.repository;
  const rows = cleanMap(map);
  const input = {
    project_id: project.id,
    integration: repo.integration,
    repository: repo.repository,
    ...(rows.length ? { branch_map: rows } : {}),
  };
  const moveInput = {
    ...input,
    ...(protect ? { apply_protection: true } : {}),
    ...(force ? { force_into_empty_branches: true } : {}),
  };
  const plan = move.data?.plan;
  const why = REASONS(plan);
  const clear = !!plan && why.size === 0;
  return (
    <Dialog open onOpenChange={(o) => !o && !move.isPending && !use.isPending && onClose()}>
      <DialogPopup className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>{t("forge.connect_repo")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-5">
          <RepoFields
            capability="git_source"
            value={repo}
            onChange={(v) => change(() => setRepo(v))}
          />
          <ChoiceField
            label={t("move.how")}
            value={how}
            onChange={(v) => change(() => setHow(v as "move" | "use"))}
            choices={[
              { value: "move", label: t("move.how_move") },
              { value: "use", label: t("move.how_use") },
            ]}
            description={t(how === "move" ? "move.how_move_help" : "move.how_use_help")}
          />
          <OptionalFields>
            <OptionalField
              label={t("forge.branch_map")}
              onOpen={() => change(() => setMap((m) => (m.length ? m : [{ forge: "" }])))}
              set={why.has("unmapped_branch")}
            >
              <BranchMap rows={map} onChange={(m) => change(() => setMap(m))} />
            </OptionalField>
            {how === "use" && (
              <OptionalField label={t("forge.path_prefix")}>
                <Field>
                  <FieldLabel>{t("forge.path_prefix")}</FieldLabel>
                  <Input
                    value={prefix}
                    onChange={(e) => setPrefix(e.target.value)}
                    placeholder="ket"
                    className="font-mono"
                  />
                  <FieldDescription>{t("forge.path_prefix_help")}</FieldDescription>
                </Field>
              </OptionalField>
            )}
          </OptionalFields>
          {how === "move" && (why.has("first_commit") || force) && (
            <SwitchRow
              checked={force}
              onChange={(v) => change(() => setForce(v))}
              label={t("move.force")}
              help={t("move.force_help")}
            />
          )}
          {how === "move" && (plan?.protection ?? []).length > 0 && (
            <SwitchRow
              checked={protect}
              onChange={setProtect}
              label={t("move.protect", {
                branches: (plan?.protection ?? []).map((p) => p.branch).join(", "),
              })}
              help={t("move.protect_help")}
            />
          )}
          {plan && <Plan plan={plan} direction="to_forge" />}
          <ErrorFix error={move.error ?? use.error} className="text-body" />
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          {how === "use" ? (
            <Button disabled={!ready} loading={use.isPending} onClick={() => setAsking(true)}>
              {t("move.use")}
            </Button>
          ) : clear ? (
            <Button loading={move.isPending} onClick={() => setAsking(true)}>
              {t("move.start")}
            </Button>
          ) : (
            <Button
              disabled={!ready}
              loading={move.isPending}
              onClick={() => move.mutate({ ...moveInput, dry_run: true })}
            >
              {t(plan ? "move.check_again" : "move.check")}
            </Button>
          )}
        </DialogFooter>
        <ConfirmDialog
          open={asking}
          onOpenChange={setAsking}
          destructive={false}
          title={t(how === "move" ? "move.confirm_to_forge" : "move.confirm_use", {
            repository: repo.repository ?? "",
          })}
          description={t(how === "move" ? "move.confirm_to_forge_body" : "move.confirm_use_body")}
          confirmLabel={t(how === "move" ? "move.start" : "move.use")}
          onConfirm={() =>
            how === "move"
              ? move.mutate(moveInput)
              : use.mutate({ ...input, mode: "forge", ...(prefix ? { path_prefix: prefix } : {}) })
          }
        />
      </DialogPopup>
    </Dialog>
  );
}

// --- forge -> Ket -------------------------------------------------------------------------------------------------

export function MoveBackDialog({ source, onClose }: { source: GitSource; onClose: () => void }) {
  const { project } = useScope();
  const [mirror, setMirror] = useState(false);
  const [secret, setSecret] = useState("");
  const [asking, setAsking] = useState(false);
  const move = useOpMutation<MoveOutput>("git_source.migrate_to_ket", {
    onSuccess: (r) => {
      if (r.migration) onClose();
    },
  });
  const change = (set: () => void) => {
    set();
    move.reset();
  };
  const input = {
    project_id: project.id,
    ...(mirror ? { keep_as_mirror: true } : {}),
    ...(mirror && secret.trim() ? { mirror_secret: secret.trim() } : {}),
  };
  const plan = move.data?.plan;
  const clear = !!plan && REASONS(plan).size === 0;
  const repository = source.repository ?? "";
  return (
    <Dialog open onOpenChange={(o) => !o && !move.isPending && onClose()}>
      <DialogPopup className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>{t("move.to_ket")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-5">
          <SwitchRow
            checked={mirror}
            onChange={(v) => change(() => setMirror(v))}
            label={t("move.mirror", { repository })}
            help={t("move.mirror_help")}
          />
          {mirror && can(project, "secrets:reveal") && (
            <Field>
              <FieldLabel>{t("move.mirror_secret")}</FieldLabel>
              <Input
                value={secret}
                onChange={(e) => change(() => setSecret(e.target.value))}
                placeholder="GIT_MIRROR_TOKEN"
                className="font-mono"
              />
              <FieldDescription>{t("move.mirror_secret_help")}</FieldDescription>
            </Field>
          )}
          {plan && <Plan plan={plan} direction="to_ket" />}
          <ErrorFix error={move.error} className="text-body" />
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          {clear ? (
            <Button loading={move.isPending} onClick={() => setAsking(true)}>
              {t("move.start")}
            </Button>
          ) : (
            <Button
              loading={move.isPending}
              onClick={() => move.mutate({ ...input, dry_run: true })}
            >
              {t(plan ? "move.check_again" : "move.check")}
            </Button>
          )}
        </DialogFooter>
        <ConfirmDialog
          open={asking}
          onOpenChange={setAsking}
          destructive={false}
          title={t("move.confirm_to_ket")}
          description={t("move.confirm_to_ket_body", { repository })}
          confirmLabel={t("move.start")}
          onConfirm={() => move.mutate(input)}
        />
      </DialogPopup>
    </Dialog>
  );
}
