// "Publish and notify" of the sub-processor list (22 §13.2): what changed, who would be told (a dry run) and from when.
// Sent mails cannot be taken back, so nothing goes out before the numbers are on screen.
import { keepPreviousData } from "@tanstack/react-query";
import { useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { useSave } from "@/components/settings/kit";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NumberRoll } from "@/components/ui/number-roll";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { FactChange } from "@/lib/legal";
import { FactChanges, useLegal } from "./parts";

interface Notice {
  version: number;
  effective_at: string;
  changes: FactChange[];
  parties: number;
  subscribers: number;
}

export function NoticeDialog({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  const { pid } = useLegal();
  const [note, setNote] = useState("");
  const [day, setDay] = useState("");
  const [to, setTo] = useState({ parties: true, subscribers: true });
  const plan = useOpQuery<Notice>(
    "subprocessors.publish_notice",
    { project_id: pid, dry_run: true },
    { enabled: open, retry: false, staleTime: 0, placeholderData: keepPreviousData },
  );
  const send = useSave("subprocessors.publish_notice", undefined, t("lgsp.sent"));
  const p = plan.data;
  const date = day || p?.effective_at || "";
  const late = date !== "" && date <= new Date().toISOString().slice(0, 10);
  const people = (p && (to.parties ? p.parties : 0) + (to.subscribers ? p.subscribers : 0)) ?? 0;
  const who = (key: "parties" | "subscribers", label: string) => (
    <div className="flex min-h-8 items-center justify-between gap-3 text-body">
      <span>{label}</span>
      <span className="flex items-center gap-3">
        <span className="text-muted-foreground tabular-nums">
          <NumberRoll>{p ? String(p[key]) : "—"}</NumberRoll>
        </span>
        <Switch
          aria-label={label}
          checked={to[key]}
          onCheckedChange={(on) => setTo((v) => ({ ...v, [key]: on }))}
        />
      </span>
    </div>
  );
  return (
    <ConfirmDialog
      open={open}
      onOpenChange={onOpenChange}
      title={t("lgsp.notify_title")}
      description={
        people === 0
          ? t("lgsp.notify_nobody")
          : people === 1
            ? t("lgsp.notify_one")
            : t("lgsp.notify_n", { n: people })
      }
      confirmLabel={t("lgsp.notify")}
      destructive={false}
      disabled={!p || late || plan.isError}
      extra={
        <div className="flex min-w-0 flex-col gap-4">
          {plan.isError ? (
            <ErrorFix error={plan.error} />
          ) : (
            <div className="max-h-48 min-h-16 overflow-y-auto rounded-lg bg-muted/60 p-3">
              {p && p.changes.length > 0 ? (
                <FactChanges changes={p.changes} />
              ) : (
                <p className="text-body text-muted-foreground">{p ? t("lgsp.no_changes") : ""}</p>
              )}
            </div>
          )}
          <div>
            {who("parties", t("lgsp.parties"))}
            {who("subscribers", t("lgsp.subscribers"))}
          </div>
          <Field>
            <FieldLabel>{t("lgsp.effective")}</FieldLabel>
            <Input
              type="date"
              className="w-44"
              value={date}
              aria-invalid={late || undefined}
              onChange={(e) => setDay(e.target.value)}
            />
            {late && (
              <p role="alert" className="text-destructive-foreground text-meta">
                {t("lgsp.effective_bad")}
              </p>
            )}
          </Field>
          <Field>
            <FieldLabel>{t("lgsp.note")}</FieldLabel>
            <Textarea
              rows={2}
              maxLength={500}
              placeholder={t("lgsp.note_example")}
              value={note}
              onChange={(e) => setNote(e.target.value)}
            />
          </Field>
        </div>
      }
      onConfirm={() =>
        send.mutateAsync({
          project_id: pid,
          ...to,
          effective_at: date,
          note: note.trim() || undefined,
        })
      }
    />
  );
}
