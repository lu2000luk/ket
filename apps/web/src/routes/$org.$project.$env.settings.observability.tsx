// `/settings/observability` (21 §5.3, §16, #403, #404, #405, #406, #414), in three tabs: the OTLP receiver and its
// store mode, the SDKs' own tracing, and the env's read-only query APIs under /obs/v1/ — the
// Tempo, Jaeger, Loki, Elasticsearch, Prometheus and metrics switches and limits (`obs_api.settings_get` / `.update`, analytics:write to edit), setup snippets per client
// (`obs_api.connect_snippet`) and a "Create read key" action: a `sat` with analytics:read on this env and only the
// `obs` surface (`keys.create`), shown once and filled into the snippets.
import { createFileRoute } from "@tanstack/react-router";
import { KeyRound } from "lucide-react";
import { useState } from "react";
import { useUrlFilter } from "@/components/filter-bar";
import {
  CodeBlock,
  Loaded,
  OpSettings,
  Section,
  SettingsGrid,
  SettingsPage,
  ShownOnce,
} from "@/components/settings/kit";
import { ReceiverSettings, TracingSettings } from "@/components/settings/telemetry";
import { NoAccess } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { ApiKey } from "@/lib/keys";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/observability")({
  head: () => ({ meta: [{ title: `${t("nav.obs_settings")} · Ket` }] }),
  component: ObservabilitySettingsPage,
});

export type ObsApiSettings = {
  env_id: string;
  base_path: string;
  tempo: boolean;
  jaeger: boolean;
  loki: boolean;
  elasticsearch: boolean;
  prometheus: boolean;
  metrics: boolean;
  product_series: number;
  max_range_days: number;
  max_metrics_range_days: number;
  max_traces: number;
  max_lines: number;
  max_series: number;
  max_points: number;
  timeout_s: number;
  concurrency: number;
  rate_per_minute: number;
};

type Snippet = { title: string; filename: string; language: string; content: string };

const CLIENTS = ["grafana", "prometheus", "jaeger_ui", "curl"] as const;
type Client = (typeof CLIENTS)[number];
const KEY_PLACEHOLDER = "$KET_OBS_KEY";

const limit = (name: keyof ObsApiSettings, min: number, max: number) => ({
  name,
  label: t(`obs.${name}` as "obs.max_traces"),
  kind: "number" as const,
  min,
  max,
  step: 1,
});

function ObservabilitySettingsPage() {
  const { org, project, env } = Route.useRouteContext();
  const q = useOpQuery<ObsApiSettings>("obs_api.settings_get", { env_id: env.id });
  const [token, setToken] = useState<string | null>(null);
  const [tab, setTab] = useUrlFilter("tab");
  if (!can(project, "analytics:read")) return <NoAccess />;
  const writable = can(project, "analytics:write");

  return (
    <SettingsPage
      title={t("nav.obs_settings")}
      agentChange={{ type: "obs_api", op: "obs_api.*" }}
      actions={
        !tab &&
        can(org, "keys:write") && (
          <CreateReadKey orgId={org.id} envId={env.id} envSlug={env.slug} onCreated={setToken} />
        )
      }
    >
      <Tabs
        className="col-span-full gap-6"
        value={tab ?? "apis"}
        onValueChange={(v: string) => setTab(v === "apis" ? undefined : v)}
      >
        <TabsList>
          <TabsTab value="apis">{t("obs.query_apis")}</TabsTab>
          <TabsTab value="receiver">{t("otlp.receiver")}</TabsTab>
          <TabsTab value="tracing">{t("strace.title")}</TabsTab>
        </TabsList>
        <TabsPanel value="receiver">
          <SettingsGrid>
            <ReceiverSettings envId={env.id} canWrite={can(project, "events:write")} />
          </SettingsGrid>
        </TabsPanel>
        <TabsPanel value="tracing">
          <SettingsGrid>
            <TracingSettings envId={env.id} canWrite={writable} />
          </SettingsGrid>
        </TabsPanel>
        <TabsPanel value="apis">
          <SettingsGrid>
            {token && <ShownOnce label={t("obs.key_created")} secret={token} />}
            <Section title={t("obs.query_apis")} wide>
              <Loaded q={q}>
                {(s) => (
                  <OpSettings
                    value={s as unknown as Record<string, unknown>}
                    update="obs_api.settings_update"
                    input={{ env_id: env.id }}
                    canWrite={writable}
                    fields={[
                      {
                        name: "tempo",
                        label: t("obs.tempo"),
                        kind: "bool",
                        help: t("obs.tempo_help"),
                      },
                      {
                        name: "jaeger",
                        label: t("obs.jaeger"),
                        kind: "bool",
                        help: t("obs.jaeger_help"),
                      },
                      {
                        name: "loki",
                        label: t("obs.loki"),
                        kind: "bool",
                        help: t("obs.loki_help"),
                      },
                      {
                        name: "elasticsearch",
                        label: t("obs.elasticsearch"),
                        kind: "bool",
                        help: t("obs.elasticsearch_help"),
                      },
                      {
                        name: "prometheus",
                        label: t("obs.prometheus"),
                        kind: "bool",
                        help: t("obs.prometheus_help"),
                      },
                      {
                        name: "metrics",
                        label: t("obs.metrics"),
                        kind: "bool",
                        help: t("obs.metrics_help"),
                      },
                      limit("max_range_days", 1, 400),
                      limit("max_metrics_range_days", 1, 3650),
                      limit("max_traces", 1, 5000),
                      limit("max_lines", 1, 5000),
                      limit("max_series", 1, 10_000),
                      limit("max_points", 100, 11_000),
                      limit("timeout_s", 1, 300),
                      limit("concurrency", 1, 64),
                      limit("rate_per_minute", 1, 6000),
                      limit("product_series", 1, 200_000),
                    ]}
                  />
                )}
              </Loaded>
            </Section>
            <Section title={t("obs.connect")} wide>
              <Tabs defaultValue="grafana">
                <TabsList variant="segmented" aria-label={t("obs.connect")}>
                  {CLIENTS.map((c) => (
                    <TabsTab key={c} value={c}>
                      {t(`obs.client.${c}`)}
                    </TabsTab>
                  ))}
                </TabsList>
                {CLIENTS.map((c) => (
                  <TabsPanel key={c} value={c}>
                    <Snippets envId={env.id} client={c} token={token} />
                  </TabsPanel>
                ))}
              </Tabs>
            </Section>
          </SettingsGrid>
        </TabsPanel>
      </Tabs>
    </SettingsPage>
  );
}

function CreateReadKey({
  orgId,
  envId,
  envSlug,
  onCreated,
}: {
  orgId: string;
  envId: string;
  envSlug: string;
  onCreated: (token: string) => void;
}) {
  const create = useOpMutation<ApiKey>("keys.create", {
    onSuccess: (k) => k.token && onCreated(k.token),
    onError: (e) => toast.error(e),
  });
  return (
    <Button
      variant="outline"
      loading={create.isPending}
      onClick={() =>
        create.mutate({
          org_id: orgId,
          kind: "sat",
          name: `obs read ${envSlug}`,
          grants: [{ perm: "analytics:read", envs: [envId] }],
          surfaces: ["obs"],
        })
      }
    >
      <KeyRound aria-hidden />
      {t("obs.create_key")}
    </Button>
  );
}

function Snippets({
  envId,
  client,
  token,
}: {
  envId: string;
  client: Client;
  token: string | null;
}) {
  const q = useOpQuery<{ client: string; snippets: Snippet[] }>("obs_api.connect_snippet", {
    env_id: envId,
    client,
  });
  return (
    <Loaded q={q} rows={2}>
      {(d) => (
        <div className="flex flex-col gap-4">
          {d.snippets.map((s) => {
            const text = token ? s.content.replaceAll(KEY_PLACEHOLDER, token) : s.content;
            return (
              <div key={s.filename} className="flex flex-col gap-2">
                <div className="flex items-center justify-between gap-3">
                  <p className="font-medium text-body">
                    {s.title}{" "}
                    <span className="font-mono text-muted-foreground text-meta">{s.filename}</span>
                  </p>
                  <CopyButton text={text} />
                </div>
                <CodeBlock label={s.title} text={text} copyButton={false} />
              </div>
            );
          })}
        </div>
      )}
    </Loaded>
  );
}

function CopyButton({ text }: { text: string }) {
  return (
    <Button
      size="sm"
      variant="ghost"
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(text);
          toast.success(t("settings.copied"));
        } catch {
          toast.error(new Error(t("keys.copy_failed")));
        }
      }}
    >
      {t("settings.copy")}
    </Button>
  );
}
