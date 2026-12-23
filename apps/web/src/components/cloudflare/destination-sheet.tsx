// One Cloudflare destination (28 §8.2, §12, #588): where it stands from Cloudflare's side and from Ket's, what to check
// when nothing arrives, its counters and limits, its key, and for a pasted one the form values and Wrangler lines.
import { useState } from "react";
import {
  Ago,
  ConfirmButton,
  Facts,
  Section,
  SettingsForm,
  useSave,
} from "@/components/settings/kit";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { CopyValue } from "@/components/ui/copy-value";
import { Disclosure } from "@/components/ui/disclosure";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { fmtBytes } from "@/lib/ai-obs";
import type { Destination } from "@/lib/cloudflare";
import { formatNumber, t } from "@/lib/i18n";
import type { CfContext } from "./page";
import { DeliveryBadge } from "./parts";
import { DestinationCard, WranglerConfig } from "./paste-steps";

export function DestinationSheet({
  c,
  d,
  onClose,
}: {
  c: CfContext;
  d: Destination | null;
  onClose: () => void;
}) {
  // the last one stays drawn while the sheet slides out
  const [last, setLast] = useState(d);
  if (d && d !== last) setLast(d);
  return (
    <Sheet open={!!d} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        {last && (
          <>
            <SheetHeader>
              <SheetTitle className="break-all font-mono">{last.name}</SheetTitle>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              <Detail key={last.id} c={c} d={last} />
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

function Detail({ c, d }: { c: CfContext; d: Destination }) {
  const envId = c.env.id;
  const mine = c.manages(d.integration_id);
  const [header, setHeader] = useState<string>();
  const input = { env_id: envId, id: d.id };
  const save = useSave<Destination>("cloudflare_destinations.update");
  const rotate = useSave<Destination>(
    "cloudflare_destinations.rotate_key",
    (r) => r.header && setHeader(r.header),
    t(d.mode === "api" ? "cf.key_rotated_api" : "cf.key_rotated"),
  );
  const cf = d.cloudflare ?? {};
  const n = d.counters ?? {};
  const wrong = d.delivery?.state !== "ok" && d.delivery?.state !== "waiting";
  const checklist = d.delivery?.checklist ?? [];
  return (
    <>
      {(checklist.length > 0 || (wrong && d.delivery?.reason)) && (
        <Alert variant={d.delivery?.state === "failing" ? "error" : "warning"}>
          <AlertTitle>{d.delivery?.reason ?? t("cf.check_these")}</AlertTitle>
          <AlertDescription>
            <ul className="flex list-disc flex-col gap-1 ps-4 text-foreground">
              {checklist.map((x) => (
                <li key={x}>{x}</li>
              ))}
            </ul>
          </AlertDescription>
        </Alert>
      )}
      <Section title={t("cf.delivery")}>
        <Facts
          items={[
            [t("cf.status"), <DeliveryBadge key="s" delivery={d.delivery} />],
            [t("cf.ket_received"), <Ago key="k" at={d.last_delivery_at} />],
            ...(d.last_error ? [[t("cf.ket_error"), d.last_error] as [string, string]] : []),
            ...(d.mode === "api"
              ? ([
                  [t("cf.cloudflare_sent"), <Ago key="c" at={cf.last_complete} />],
                  ...(cf.error || cf.problem
                    ? [[t("cf.cloudflare_error"), cf.error || cf.problem]]
                    : []),
                  [
                    t("cf.workers"),
                    // an account can have hundreds: the list scrolls, the settings below stay in reach
                    <span key="w" className="block max-h-24 overflow-y-auto">
                      {(cf.workers ?? []).join(", ") || "—"}
                    </span>,
                  ],
                ] as [string, React.ReactNode][])
              : []),
            [t("cf.items"), formatNumber(n.items ?? 0)],
            [t("cf.data"), fmtBytes(n.bytes ?? 0)],
            ...((n.limited ?? 0) > 0
              ? [[t("cf.limited"), formatNumber(n.limited ?? 0)] as [string, string]]
              : []),
            ...((n.rejected ?? 0) > 0
              ? [[t("cf.rejected"), formatNumber(n.rejected ?? 0)] as [string, string]]
              : []),
            ...((n.sampled ?? 0) > 0
              ? [[t("cf.sampled_out"), formatNumber(n.sampled ?? 0)] as [string, string]]
              : []),
          ]}
        />
      </Section>
      <Section title={t("cf.key")}>
        <div className="flex min-h-7 flex-wrap items-center justify-between gap-3">
          <span className="font-mono text-mono">{d.key_prefix ?? "ket_sk_"}…</span>
          {c.mint && mine && d.mode !== "paste" && (
            <ConfirmButton
              label={t("cf.new_key")}
              title={t("cf.new_key_title", { name: d.name ?? "" })}
              description={t(d.mode === "api" ? "cf.new_key_api_body" : "cf.new_key_body")}
              variant="outline"
              pending={rotate.isPending}
              onConfirm={() => rotate.mutate(input)}
            />
          )}
        </div>
        {d.mode === "tail" && header && (
          <p className="mt-3 flex flex-col gap-1 [overflow-wrap:anywhere]">
            <CopyValue value={header.replace(/^Bearer /, "")} label={t("cf.key")} />
            <span className="text-meta text-warning-foreground">{t("cf.shown_once")}</span>
          </p>
        )}
      </Section>
      {d.mode === "paste" && c.mint && mine && (
        <>
          <DestinationCard envId={envId} d={d} header={header} onHeader={setHeader} />
          <Disclosure title={t("cf.step_wire")}>
            <WranglerConfig envId={envId} destinations={[d]} />
          </Disclosure>
        </>
      )}
      <Section title={t("cf.settings")} variant="flush">
        <SettingsForm
          key={d.updated_at}
          disabled={!c.write || !mine}
          fields={[
            {
              name: "sample_ratio",
              label: t("cf.keep_share_ratio"),
              kind: "number",
              min: 0,
              max: 1,
              step: "any",
              required: true,
              help: t("cf.keep_share_hint"),
            },
            {
              name: "items_per_min",
              label: t("cf.items_per_min"),
              kind: "number",
              min: 1,
              nullable: true,
              placeholder: String(d.items_per_min_default ? (d.items_per_min ?? "") : ""),
              help: t("cf.items_per_min_hint"),
            },
            {
              name: "silence_after_s",
              label: t("cf.silence_after"),
              kind: "number",
              min: 0,
              nullable: true,
              placeholder: String(d.silence_after_s_default ? (d.silence_after_s ?? "") : ""),
              help: t("cf.silence_after_hint"),
            },
            {
              name: "service_map",
              label: t("cf.service_map"),
              kind: "json",
              optional: true,
              placeholder: '{"shop-worker": "shop-api"}',
              help: t("cf.service_map_hint"),
            },
          ]}
          value={{
            sample_ratio: d.sample_ratio,
            items_per_min: d.items_per_min_default ? null : d.items_per_min,
            silence_after_s: d.silence_after_s_default ? null : d.silence_after_s,
            service_map: Object.keys(d.service_map ?? {}).length ? d.service_map : null,
          }}
          pending={save.isPending}
          onSave={(changes) =>
            save.mutate({
              ...input,
              ...changes,
              ...("service_map" in changes ? { service_map: changes.service_map ?? {} } : {}),
            })
          }
        />
      </Section>
    </>
  );
}
