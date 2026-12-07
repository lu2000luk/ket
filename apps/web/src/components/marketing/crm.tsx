// CRM sync parts (08 `/messaging/crm`, 05 §11.9, R-30): destination forms built from each CRM kind's fields (secrets
// write-only), the destination sheet with its connection test, and labels the sync pages share.
import { CircleCheck, CircleX } from "lucide-react";
import { useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { Choice } from "@/components/data/parts";
import { F, label, useScope } from "@/components/marketing/shared";
import { SettingsForm, useSave } from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  type AudienceSync,
  CRM_FIELDS,
  CRM_KINDS,
  type CrmKind,
  type ProviderSchema,
  providerFields,
  type SyncDestination,
  sentence,
  splitSecrets,
} from "@/lib/marketing";
import { can } from "@/lib/session";

const fieldLabel = (name: string) =>
  (t(`mk.f_${name}` as MessageKey) as string | undefined) ?? sentence(name.replaceAll("_", " "));

/** A CRM kind's fields as a config schema, so destinations share the generated provider forms. */
export function crmSchema(kind: CrmKind): ProviderSchema {
  const fields = CRM_FIELDS[kind];
  return {
    type: "object",
    properties: Object.fromEntries(
      fields.map((f) => [f.name, { type: "string", ...(f.secret ? { writeOnly: true } : {}) }]),
    ),
    required: fields.filter((f) => f.required).map((f) => f.name),
  };
}

export const SYNC_TONE = { active: "success", paused: "warning", failing: "error" } as const;

export function SyncStatus({ sync: s }: { sync: AudienceSync }) {
  return (
    <StatusBadge
      tone={SYNC_TONE[s.status]}
      label={
        s.status === "failing" && s.failure_streak > 0
          ? t("mk.failing_n", { n: s.failure_streak })
          : label("status", s.status)
      }
    />
  );
}

export function DestinationLabel({ d }: { d: SyncDestination | undefined }) {
  if (!d) return <span className="text-muted-foreground">—</span>;
  return (
    <span className="inline-flex min-w-0 items-center gap-1.5 [&_svg]:size-4 [&_svg]:shrink-0 [&_svg]:text-muted-foreground">
      {kindIcon(d.kind)}
      <span className="truncate">{d.name}</span>
    </span>
  );
}

export function NewDestinationDialog({ onClose }: { onClose: () => void }) {
  const { env } = useScope();
  const [kind, setKind] = useState<CrmKind>("hubspot");
  const schema = crmSchema(kind);
  const create = useSave("sync_destinations.create", onClose, t("mk.destination_added"));
  const name = label("crm", kind);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle>{t("mk.add_destination")}</DialogTitle>
        </DialogHeader>
        <SettingsForm
          key={kind}
          dialog
          fields={[
            { name: "name", label: t("mk.name"), kind: "text", required: true },
            ...providerFields(schema, fieldLabel).map((f) =>
              f.kind === "secret" ? { ...f, placeholder: "" } : f,
            ),
          ]}
          value={{ name }}
          pending={create.isPending}
          saveLabel={t("mk.add")}
          onSave={(changes) => {
            const { name: n, ...rest } = { name, ...changes } as Record<string, unknown>;
            const { config, secrets } = splitSecrets(schema, rest);
            create.mutate({ env_id: env.id, kind, name: n, config, secrets });
          }}
        >
          <F label={t("mk.crm")} wide>
            <Choice
              label={t("mk.crm")}
              className="w-full"
              value={kind}
              onChange={(v) => setKind(v as CrmKind)}
              options={CRM_KINDS.map((k) => ({
                value: k,
                label: label("crm", k),
                icon: kindIcon(k),
              }))}
            />
          </F>
        </SettingsForm>
      </DialogPopup>
    </Dialog>
  );
}

interface TestResult {
  ok: boolean;
  error: string | null;
  latency_ms: number | null;
  info?: Record<string, unknown> | null;
}

export function DestinationSheet({
  destination: d,
  onClose,
}: {
  destination: SyncDestination;
  onClose: () => void;
}) {
  const { env, project } = useScope();
  const admin = can(project, "messaging:admin");
  const schema = crmSchema(d.kind);
  const update = useSave<SyncDestination>("sync_destinations.update");
  const [result, setResult] = useState<TestResult | null>(null);
  const test = useSave<TestResult>("sync_destinations.test", setResult, null);
  const fields = providerFields(schema, fieldLabel).map((f) =>
    f.kind === "secret" && d.secret_keys.includes(f.name)
      ? { ...f, required: false, placeholder: t("mk.secret_stored") }
      : f,
  );
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle className="flex min-w-0 items-center gap-2">
            <DestinationLabel d={d} />
          </SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          <SettingsForm
            key={d.updated_at}
            layout="plain"
            disabled={!admin}
            fields={[
              { name: "name", label: t("mk.name"), kind: "text", required: true },
              ...fields,
            ]}
            value={{ name: d.name, ...d.config }}
            pending={update.isPending}
            onSave={(changes) => {
              const { name, ...rest } = changes;
              const { config, secrets } = splitSecrets(schema, rest);
              update.mutate({
                env_id: env.id,
                id: d.id,
                ...(name !== undefined ? { name } : {}),
                ...(Object.keys(config).length ? { config: { ...d.config, ...config } } : {}),
                ...(Object.keys(secrets).length ? { secrets } : {}),
              });
            }}
          />
          {d.kind === "webhook" && d.signing_secret && (
            <p className="text-meta text-muted-foreground">{t("mk.signing_secret_set")}</p>
          )}
          {admin && (
            <div className="flex flex-col gap-3 border-t pt-5">
              <Button
                variant="outline"
                className="self-start"
                loading={test.isPending}
                onClick={() => {
                  setResult(null);
                  test.mutate({ env_id: env.id, id: d.id });
                }}
              >
                {t("mk.test_connection")}
              </Button>
              {result && (
                <p
                  role="status"
                  className={
                    result.ok
                      ? "flex items-start gap-1.5 text-body text-success-foreground"
                      : "flex items-start gap-1.5 text-body text-destructive-foreground"
                  }
                >
                  {result.ok ? (
                    <CircleCheck aria-hidden className="mt-0.5 size-4 shrink-0" />
                  ) : (
                    <CircleX aria-hidden className="mt-0.5 size-4 shrink-0" />
                  )}
                  <span className="min-w-0 break-words">
                    {result.ok
                      ? t("mk.test_connection_ok", { ms: result.latency_ms ?? 0 })
                      : (result.error ?? t("mk.test_failed"))}
                  </span>
                </p>
              )}
            </div>
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

/** The env's destinations (for names and pickers). */
export function useDestinations() {
  const { env } = useScope();
  return useOpQuery<{ destinations: SyncDestination[] }>("sync_destinations.list", {
    env_id: env.id,
    limit: 200,
  });
}

/** A run's counts as one line: "+120 · ~4 · −2 · 3 skipped". */
export function resultLine(r: AudienceSync["last_result"]): string | null {
  if (!r) return null;
  const parts = [
    r.added ? `+${formatNumber(r.added)}` : null,
    r.updated ? `~${formatNumber(r.updated)}` : null,
    r.removed ? `−${formatNumber(r.removed)}` : null,
    r.skipped ? t("mk.n_skipped", { n: formatNumber(r.skipped) }) : null,
    r.failed ? t("mk.n_failed", { n: formatNumber(r.failed) }) : null,
  ].filter(Boolean);
  return parts.length ? parts.join(" · ") : t("mk.no_changes");
}
