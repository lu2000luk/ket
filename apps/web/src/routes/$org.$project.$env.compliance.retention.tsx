// `/compliance/retention` (08 §2.5, 06 §5.5): retention per data kind (retention_policies.list/update). A shorter
// retention asks first (existing data past it is deleted at the next daily window); the answer's `existing_data`
// says what happens to data already stored.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import {
  Loaded,
  Section,
  SettingsPage,
  shortensRetention,
  useSave,
  when,
} from "@/components/settings/kit";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/compliance/retention")({
  head: () => ({ meta: [{ title: `${t("nav.retention")} · Ket` }] }),
  component: RetentionPage,
});

type Policy = Schemas["RetentionPolicy"];

function RetentionPage() {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["RetentionPoliciesListOutput"]>("retention_policies.list", {
    env_id: env.id,
  });
  const admin = can(project, "compliance:admin");
  return (
    <SettingsPage title={t("nav.retention")} description={t("retention.body")}>
      <Section title={t("retention.policies")} description={t("retention.policies_body")}>
        <Loaded q={q}>
          {(d) => (
            <Table aria-label={t("retention.policies")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("retention.kind")}</TableHead>
                  <TableHead>{t("retention.stores")}</TableHead>
                  <TableHead>{t("retention.days")}</TableHead>
                  <TableHead>{t("retention.updated")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.policies ?? []).map((p) => (
                  <PolicyRow key={`${p.data_kind}:${p.days}`} p={p} admin={admin} />
                ))}
              </TableBody>
            </Table>
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}

function PolicyRow({ p, admin }: { p: Policy; admin: boolean }) {
  const { env } = Route.useRouteContext();
  const [text, setText] = useState(p.days == null ? "" : String(p.days));
  // `send` is what is saved (null = the default), `days` is the new effective retention shown in the dialog
  const [confirm, setConfirm] = useState<{ send: number | null; days: number } | null>(null);
  const save = useSave<Schemas["RetentionPoliciesUpdateOutput"]>(
    "retention_policies.update",
    (r) =>
      r.existing_data && toast.success(t(`retention.existing.${r.existing_data}` as MessageKey)),
    null,
  );
  const send = (days: number | null) =>
    save.mutate({ env_id: env.id, data_kind: p.data_kind, days });

  /** Saves `days` (null = back to the default), asking first when the effective retention gets shorter. */
  function change(days: number | null) {
    const effective = days ?? p.default_days;
    if (typeof effective === "number" && shortensRetention(p.days, effective))
      setConfirm({ send: days, days: effective });
    else send(days);
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    const days = text.trim() === "" ? null : Number(text);
    if (days !== null && !Number.isInteger(days)) return;
    if (days === p.days) return;
    change(days);
  }

  const label = p.data_kind ?? "";
  return (
    <TableRow>
      <TableCell className="font-mono text-xs">
        {label}
        {p.custom && (
          <Badge variant="info" className="ml-2">
            {t("retention.custom")}
          </Badge>
        )}
      </TableCell>
      <TableCell className="text-muted-foreground text-xs">{p.stores}</TableCell>
      <TableCell>
        {admin ? (
          <form className="flex flex-wrap items-center gap-2" onSubmit={submit}>
            <Input
              type="number"
              className="w-28"
              aria-label={t("retention.days_for", { kind: label })}
              min={p.min_days}
              max={p.max_days}
              step={1}
              value={text}
              placeholder={p.default_days == null ? t("retention.off") : String(p.default_days)}
              onChange={(e) => setText(e.target.value)}
            />
            <Button type="submit" size="sm" variant="outline" loading={save.isPending}>
              {t("common.save")}
            </Button>
            {p.custom && (
              <Button type="button" size="sm" variant="ghost" onClick={() => change(null)}>
                {t("retention.reset")}
              </Button>
            )}
            <span className="text-muted-foreground text-xs">
              {t("retention.range", { min: p.min_days ?? 1, max: p.max_days ?? 3650 })}
            </span>
          </form>
        ) : (
          <span className="tabular-nums">{p.days ?? t("retention.off")}</span>
        )}
      </TableCell>
      <TableCell className="whitespace-nowrap text-xs">{when(p.updated_at)}</TableCell>
      <AlertDialog open={confirm !== null} onOpenChange={(o) => !o && setConfirm(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("retention.shorten_title", { kind: label })}</AlertDialogTitle>
            <AlertDialogDescription>
              {t("retention.shorten_body", { days: confirm?.days ?? 0 })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              onClick={() => {
                if (confirm !== null) send(confirm.send);
                setConfirm(null);
              }}
            >
              {t("retention.shorten")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </TableRow>
  );
}
