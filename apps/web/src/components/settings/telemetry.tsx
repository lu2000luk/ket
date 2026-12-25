// How an environment takes telemetry in (12 §6.2, 21 §5.2, §16): the OTLP receiver with its store mode, and the
// tracing the installed SDKs do by themselves (21 §6.1).
import { Link, useParams } from "@tanstack/react-router";
import { useState } from "react";
import { ToggleChips } from "@/components/toggle-chips";
import { Alert, AlertAction, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type FieldSpec, Loaded, Section, SettingsForm, useSave } from "./kit";
import { signalOptions } from "./obs-install";

type Receiver = { store: "all" | "forward_only"; lost_signals: string[] } & Record<string, unknown>;

/** [name, min, max] as `Ket.Otel.Settings` bounds them; op-inputs.test.ts fails when they drift */
export const LIMITS: [string, number, number][] = [
  ["max_items", 1, 50_000],
  ["max_attributes", 1, 1024],
  ["max_attribute_value_bytes", 64, 65_536],
  ["max_log_body_bytes", 256, 1_048_576],
  ["max_span_events", 0, 1024],
  ["max_span_links", 0, 1024],
  ["max_series_per_metric", 1, 1_000_000],
  ["federation_cache_s", 0, 600],
  ["max_forward_rules", 1, 200],
  ["max_forward_destinations", 1, 100],
];

export function ReceiverSettings({ envId, canWrite }: { envId: string; canWrite: boolean }) {
  const input = { env_id: envId };
  const { org, project, env } = useParams({ strict: false }) as Record<string, string>;
  const q = useOpQuery<Receiver>("otel_settings.get", input);
  const [asking, setAsking] = useState<Record<string, unknown> | null>(null);
  const save = useSave("otel_settings.update", () => setAsking(null));
  const fields: FieldSpec[] = [
    { name: "enabled", label: t("otlp.enabled"), kind: "bool", help: t("otlp.enabled_help") },
    {
      name: "accept_publishable_keys",
      label: t("otlp.publishable"),
      kind: "bool",
      help: t("otlp.publishable_help"),
    },
    {
      name: "store",
      label: t("otlp.store"),
      kind: "select",
      required: true,
      options: (["all", "forward_only"] as const).map((v) => ({
        value: v,
        label: t(`otlp.store.${v}`),
      })),
      help: t("otlp.store_help"),
    },
    ...LIMITS.map(([name, min, max]) => ({
      name,
      label: t(`otlp.${name}` as MessageKey),
      kind: "number" as const,
      required: true,
      min,
      max,
      step: 1,
    })),
  ];
  return (
    <Section variant="flush" wide>
      <Loaded q={q}>
        {(s) => (
          <>
            {s.lost_signals.length > 0 && (
              <div className="p-4 pb-0">
                <Alert variant="warning">
                  <AlertDescription>
                    {t("otlp.lost", {
                      signals: signalOptions(s.lost_signals)
                        .map((o) => o.label)
                        .join(", "),
                    })}
                  </AlertDescription>
                  <AlertAction>
                    <Button
                      size="xs"
                      variant="outline"
                      render={
                        <Link
                          to="/$org/$project/$env/settings/integrations"
                          params={{ org, project, env }}
                        />
                      }
                    >
                      {t("nav.integrations")}
                    </Button>
                  </AlertAction>
                </Alert>
              </div>
            )}
            <SettingsForm
              key={JSON.stringify(s)}
              fields={fields}
              value={s}
              disabled={!canWrite}
              pending={save.isPending && !asking}
              onSave={(c) =>
                c.store === "forward_only" ? setAsking(c) : save.mutate({ ...input, ...c })
              }
            />
          </>
        )}
      </Loaded>
      <ConfirmDialog
        open={asking !== null}
        onOpenChange={(o) => !o && setAsking(null)}
        title={t("otlp.forward_only_title")}
        description={t("otlp.forward_only_body")}
        confirmLabel={t("otlp.forward_only_go")}
        destructive
        keepOpen
        pending={save.isPending}
        error={save.error}
        onConfirm={() => save.mutate({ ...input, ...asking })}
      />
    </Section>
  );
}

const PLATFORMS = ["browser", "mobile"] as const;
/** the switches in the order an app meets them */
const ORDER =
  "page_load routes fetch xhr vitals interactions long_tasks resources app_start screens http frames".split(
    " ",
  );
type Switches = Record<string, boolean>;
export type Tracing = {
  enabled: boolean;
  sample: number;
  propagate_origins: string[];
  browser: Switches;
  mobile: Switches;
  event_trace_ids: boolean;
};

/** The switches of a platform that differ from the stored ones: the update merges them one by one. */
export const switched = (stored: Switches, on: string[]): Switches =>
  Object.fromEntries(
    Object.keys(stored)
      .filter((k) => stored[k] !== on.includes(k))
      .map((k) => [k, on.includes(k)]),
  );

const isOn = (s: Switches) => Object.keys(s).filter((k) => s[k]);

export function TracingSettings({ envId, canWrite }: { envId: string; canWrite: boolean }) {
  const q = useOpQuery<Tracing>("tracing_settings.get", { env_id: envId });
  return (
    <Section variant="flush" wide>
      <Loaded q={q}>
        {(s) => <TracingForm key={JSON.stringify(s)} value={s} envId={envId} canWrite={canWrite} />}
      </Loaded>
    </Section>
  );
}

function TracingForm({
  value: s,
  envId,
  canWrite,
}: {
  value: Tracing;
  envId: string;
  canWrite: boolean;
}) {
  const [on, setOn] = useState({ browser: isOn(s.browser), mobile: isOn(s.mobile) });
  const save = useSave("tracing_settings.update");
  const extra = Object.fromEntries(
    PLATFORMS.map((p) => [p, switched(s[p], on[p])] as const).filter(
      ([, v]) => Object.keys(v).length > 0,
    ),
  );
  return (
    <SettingsForm
      value={{ ...s, sample: Math.round(s.sample * 10_000) / 100 }}
      disabled={!canWrite}
      pending={save.isPending}
      extra={extra}
      onReset={() => setOn({ browser: isOn(s.browser), mobile: isOn(s.mobile) })}
      onSave={({ sample, ...c }) =>
        save.mutate({
          env_id: envId,
          ...c,
          ...(typeof sample === "number" ? { sample: sample / 100 } : {}),
        })
      }
      fields={[
        {
          name: "enabled",
          label: t("strace.enabled"),
          kind: "bool",
          help: t("strace.enabled_help"),
        },
        {
          name: "event_trace_ids",
          label: t("strace.event_ids"),
          kind: "bool",
          help: t("strace.event_ids_help"),
        },
        {
          name: "sample",
          label: t("strace.sample"),
          kind: "number",
          required: true,
          min: 0,
          max: 100,
          help: t("strace.sample_help", { n: formatNumber(10) }),
        },
        {
          name: "propagate_origins",
          label: t("strace.origins"),
          kind: "lines",
          help: t("strace.origins_help"),
          placeholder: "self\nhttps://api.example.com\nhttps://*.example.com",
        },
      ]}
      after={
        <div className="col-span-full grid gap-5 lg:grid-cols-2">
          {PLATFORMS.map((p) => (
            <ToggleChips
              key={p}
              label={t(`strace.${p}`)}
              options={Object.keys(s[p])
                .sort((a, b) => ORDER.indexOf(a) - ORDER.indexOf(b))
                .map((k) => ({
                  value: k,
                  label: t(`strace.${p}.${k}` as MessageKey) ?? k,
                }))}
              value={on[p]}
              disabled={!canWrite}
              onChange={(v) => setOn({ ...on, [p]: v })}
            />
          ))}
        </div>
      }
    />
  );
}
