// `/compliance/retention` (08 §2.5, 06 §5.5): retention per data kind (retention_policies.list/update). A shorter
// retention asks first (existing data past it is deleted at the next daily window); the answer's `existing_data`
// says what happens to data already stored.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import {
  Ago,
  ConfirmDialog,
  Loaded,
  Section,
  SettingsPage,
  shortensRetention,
  useSave,
} from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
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
    <SettingsPage wide title={t("nav.retention")} description={t("retention.body")}>
      <Section
        title={t("retention.policies")}
        description={t("retention.policies_body")}
        variant="flush"
      >
        <Loaded q={q}>
          {(d) => (
            <ul aria-label={t("retention.policies")} className="divide-y">
              {(d.policies ?? []).map((p) => (
                <PolicyRow key={`${p.data_kind}:${p.days}`} p={p} admin={admin} />
              ))}
            </ul>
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
    <li className="flex flex-wrap items-center justify-between gap-x-6 gap-y-3 px-4 py-3">
      <div className="flex min-w-0 flex-1 basis-64 flex-col gap-0.5">
        <span className="flex items-center gap-2">
          <span className="font-medium font-mono text-mono">{label}</span>
          {p.custom && <StatusBadge tone="info" label={t("retention.custom")} />}
        </span>
        <span className="text-meta text-muted-foreground">{p.stores}</span>
      </div>
      {admin ? (
        <form className="flex flex-wrap items-center gap-2" onSubmit={submit}>
          <span className="text-meta text-muted-foreground tabular-nums">
            {t("retention.range", { min: p.min_days ?? 1, max: p.max_days ?? 3650 })}
          </span>
          <Input
            type="number"
            size="sm"
            className="w-24 text-end tabular-nums"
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
          {/* a fixed slot, so the inputs line up whether or not a row has a custom value */}
          <span className="w-28">
            {p.custom && (
              <Button type="button" size="sm" variant="ghost" onClick={() => change(null)}>
                {t("retention.reset")}
              </Button>
            )}
          </span>
        </form>
      ) : (
        <span className="tabular-nums">
          {p.days == null ? t("retention.off") : t("settings.days", { n: p.days })}
        </span>
      )}
      <span className="w-28 text-end text-meta text-muted-foreground">
        <Ago at={p.updated_at} />
      </span>
      <ConfirmDialog
        open={confirm !== null}
        onOpenChange={(o) => !o && setConfirm(null)}
        title={t("retention.shorten_title", { kind: label })}
        description={t("retention.shorten_body", { days: confirm?.days ?? 0 })}
        confirmLabel={t("retention.shorten")}
        onConfirm={() => {
          if (confirm !== null) send(confirm.send);
          setConfirm(null);
        }}
      />
    </li>
  );
}
