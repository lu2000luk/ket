// Scheduled flag changes (05 §5.3): a state patch applied at `run_at` by the scheduler. The list item, the patch in
// words, and the dialog that schedules one (`flags.schedule_change`, checked with its dry run on submit).
import { useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { ConfirmButton } from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { describeServe, type Serve } from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { Choice } from "./choice";
import { useApprovalSent } from "./use-flag";

export interface ScheduledChange {
  id: string;
  key: string;
  run_at: string;
  patch: Record<string, unknown>;
  status: "pending" | "applied" | "failed" | "cancelled";
  comment: string | null;
  created_by: string;
  applied_at: string | null;
  error: string | null;
}

/** "Turn on", "Turn off", "Default: on", or the changed fields. */
export function describePatch(patch: Record<string, unknown>): string {
  const parts: string[] = [];
  if (patch.enabled === true) parts.push(t("flags.sched_turn_on"));
  if (patch.enabled === false) parts.push(t("flags.sched_turn_off"));
  if (patch.default_serve)
    parts.push(t("flags.sched_default", { serve: describeServe(patch.default_serve as Serve) }));
  const rest = Object.keys(patch).filter((k) => k !== "enabled" && k !== "default_serve");
  if (rest.length) parts.push(t("flags.sched_fields", { fields: rest.join(", ") }));
  return parts.join(" · ") || "—";
}

/** One scheduled change: what, when (relative, absolute on hover), status, and Cancel while pending. */
export function ScheduledItem({
  change: c,
  envId,
  canWrite,
  showKey,
}: {
  change: ScheduledChange;
  envId: string;
  canWrite: boolean;
  showKey?: boolean;
}) {
  const cancel = useOpMutation("flags.cancel_scheduled_change", {
    onSuccess: () => toast.success(t("flags.sched_cancel_done")),
    onError: (e) => toast.error(e),
  });
  const what = describePatch(c.patch);
  return (
    <li className="flex min-w-0 flex-col gap-1 p-3">
      <div className="flex min-w-0 items-center gap-2">
        <span className="min-w-0 flex-1 truncate font-medium text-body" title={what}>
          {showKey && <code className="me-2 text-mono text-muted-foreground">{c.key}</code>}
          {what}
        </span>
        <StatusBadge status={c.status} label={t(`flags.sched_${c.status}` as MessageKey)} />
      </div>
      <p className="text-meta text-muted-foreground">
        <time dateTime={c.run_at} title={formatDateTime(c.run_at)}>
          {formatAgo(c.run_at)}
        </time>
        {c.comment && ` · ${c.comment}`}
      </p>
      {c.error && <p className="text-destructive-foreground text-meta">{c.error}</p>}
      {canWrite && c.status === "pending" && (
        <div>
          <ConfirmButton
            size="xs"
            label={t("flags.sched_cancel")}
            ariaLabel={t("flags.sched_cancel_of", { what })}
            title={t("flags.sched_cancel_title")}
            description={t("flags.sched_cancel_body", { what, at: formatDateTime(c.run_at) })}
            confirmLabel={t("flags.sched_cancel_confirm")}
            pending={cancel.isPending}
            onConfirm={() => cancel.mutate({ env_id: envId, id: c.id })}
          />
        </div>
      )}
    </li>
  );
}

type Action = "on" | "off" | "default";

/** `datetime-local` text one hour from now, rounded to the minute. */
const inAnHour = () => {
  const d = new Date(Date.now() + 3_600_000);
  d.setSeconds(0, 0);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
};

export function ScheduleDialog({
  open,
  onOpenChange,
  envId,
  envName,
  flagKey,
  variants,
  enabled,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  envId: string;
  envName: string;
  flagKey: string;
  variants: string[];
  enabled: boolean;
}) {
  const [when, setWhen] = useState(inAnHour);
  const [action, setAction] = useState<Action>(enabled ? "off" : "on");
  const [variant, setVariant] = useState(variants.at(-1) ?? "");
  const [comment, setComment] = useState("");
  const sent = useApprovalSent();
  const save = useOpMutation("flags.schedule_change", {
    onSuccess: () => {
      toast.success(t("flags.sched_saved"));
      onOpenChange(false);
    },
    onError: (e) =>
      sent(e, () => {
        save.reset();
        onOpenChange(false);
      }),
  });
  const at = new Date(when);
  const future = Number.isFinite(at.getTime()) && at.getTime() > Date.now();
  const patch =
    action === "default" ? { default_serve: { variant } } : { enabled: action === "on" };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <DialogHeader>
          <DialogTitle>{t("flags.sched_new")}</DialogTitle>
          <DialogDescription>{t("flags.sched_new_body", { env: envName })}</DialogDescription>
        </DialogHeader>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (future)
              save.mutate({
                env_id: envId,
                key: flagKey,
                run_at: at.toISOString(),
                patch,
                ...(comment.trim() ? { comment: comment.trim() } : {}),
              });
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("flags.sched_when")}</FieldLabel>
              <Input
                type="datetime-local"
                value={when}
                aria-invalid={!future ? true : undefined}
                onChange={(e) => setWhen(e.target.value)}
              />
              <FieldDescription>
                {future ? formatDateTime(at.toISOString()) : t("flags.sched_future")}
              </FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("flags.sched_what")}</FieldLabel>
              <Choice
                label={t("flags.sched_what")}
                value={action}
                options={[
                  ["on", t("flags.sched_turn_on")],
                  ["off", t("flags.sched_turn_off")],
                  ["default", t("flags.sched_serve_default")],
                ]}
                onChange={setAction}
              />
            </Field>
            {action === "default" && (
              <Field>
                <FieldLabel>{t("flags.variant")}</FieldLabel>
                <Choice
                  label={t("flags.sched_variant")}
                  value={variant}
                  options={variants.map((v) => [v, v])}
                  onChange={setVariant}
                />
              </Field>
            )}
            <Field>
              <FieldLabel>
                {t("flags.comment")}{" "}
                <span className="text-muted-foreground">{t("flags.optional")}</span>
              </FieldLabel>
              <Textarea rows={2} value={comment} onChange={(e) => setComment(e.target.value)} />
            </Field>
            {save.isError && <ErrorFix error={save.error} className="text-sm" />}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!future} loading={save.isPending}>
              {t("flags.sched_submit")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
