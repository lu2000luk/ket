// Instance settings → Railway, Overview (27 §24, #575): the banner while unconnected; the connection (state, token
// kind, reach, health, Replace token) and its settings (edge sync, background API share, RailQL); the API budget;
// usage and cost (`railway_usage.get`); recommended settings with apply; limits; deploy events, the tracing export
// and the Sign in with Railway app; what Ket detected at boot and the replica preflight.
import { AlertTriangle, CircleCheck, CircleX, Info, MoreHorizontal } from "lucide-react";
import { type ReactNode, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard } from "@/components/kpi";
import {
  Ago,
  ConfirmButton,
  ConfirmDialog,
  Facts,
  Loaded,
  Section,
  SettingsForm,
  useSave,
} from "@/components/settings/kit";
import { EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Progress, ProgressIndicator, ProgressTrack } from "@/components/ui/progress";
import { useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type Status, usd } from "@/lib/railway";
import type { Out } from "@/lib/scripts";
import type { MeOrg } from "@/lib/session";
import { en } from "@/messages/en";
import { ConnectDialog, RailwayBanner } from "./connect";
import { ConnectionState, Region } from "./parts";

type Usage = Out<"railway_usage.get">;
type Project = NonNullable<Usage["projects"]>[number];
type Measurement = NonNullable<Project["measurements"]>[number];
type SettingsCheck = Out<"railway_settings.check">;
type CheckRow = NonNullable<SettingsCheck["checks"]>[number];
type Integration = Out<"integrations.get">;

// Railway enums (usage measurements, restart policies) as words; an unknown value stays as sent
const enumLabel = (prefix: "rw.meas." | "rw.policy.", v: string) =>
  `${prefix}${v}` in en ? t(`${prefix}${v}` as MessageKey) : v;

const mono = (v: string | null | undefined) =>
  v ? <span className="font-mono text-mono [overflow-wrap:anywhere]">{v}</span> : "—";

export function RailwayOverview({ org, status: s }: { org: MeOrg; status: Status }) {
  const c = s.connection;
  return (
    <>
      <RailwayBanner org={org} />
      {c && <Connection org={org} status={s} />}
      {c && <Budget status={s} />}
      {c && <UsageCost orgId={org.id} install={c.id ?? ""} />}
      {c && s.detected && <Recommended orgId={org.id} />}
      {c && s.detected && <Limits orgId={org.id} />}
      {c && <Extras org={org} status={s} />}
      {s.detected && <Detection status={s} />}
      <OAuthApp orgId={org.id} />
    </>
  );
}

function Connection({ org, status: s }: { org: MeOrg; status: Status }) {
  const c = s.connection ?? {};
  const [rotate, setRotate] = useState(false);
  const install = useOpQuery<Integration>("integrations.get", { org_id: org.id, id: c.id });
  const save = useSave("integrations.update");
  const cfg = (install.data?.config ?? {}) as Record<string, unknown>;
  return (
    <>
      <Section
        title={t("rw.connection")}
        actions={
          <Button size="sm" variant="outline" onClick={() => setRotate(true)}>
            {t("rw.replace_token")}
          </Button>
        }
      >
        <Facts
          items={[
            [t("rw.status"), <ConnectionState key="s" status={c.status} />],
            [t("rw.token_kind"), c.token_kind ? t(`rw.kind_${c.token_kind}` as MessageKey) : "—"],
            [t("rw.project"), s.railway?.project_name ?? mono(c.project_id)],
            [t("rw.environment"), s.railway?.environment_name ?? mono(c.environment_id)],
            [t("rw.tracked"), formatNumber(c.services?.length ?? 0)],
            [t("rw.last_check"), <Ago key="a" at={c.last_check_at} />],
            ...(c.last_error
              ? [
                  [
                    t("rw.last_error"),
                    <span key="e" className="text-destructive-foreground">
                      {c.last_error}
                    </span>,
                  ] as [string, ReactNode],
                ]
              : []),
          ]}
        />
      </Section>
      <Section title={t("rw.connection_settings")} variant="flush">
        <Loaded q={install}>
          {() => (
            <SettingsForm
              key={JSON.stringify(cfg)}
              fields={[
                {
                  name: "edge_sync",
                  label: t("rw.edge_sync"),
                  kind: "select",
                  options: (["errors", "kept", "all", "off"] as const).map((v) => ({
                    value: v,
                    label: t(`rw.edge_${v}` as MessageKey),
                  })),
                },
                {
                  name: "budget_share",
                  label: t("rw.budget_share"),
                  kind: "number",
                  min: 0.1,
                  max: 0.9,
                  step: 0.05,
                  placeholder: "0.5",
                  help: t("rw.budget_share_hint"),
                },
                { name: "railql", label: t("rw.railql"), kind: "bool" },
              ]}
              value={{
                edge_sync: cfg.edge_sync ?? c.edge_sync ?? "errors",
                budget_share: cfg.budget_share,
                railql: cfg.railql === true,
              }}
              pending={save.isPending}
              onSave={(config) => save.mutate({ org_id: org.id, id: c.id, config })}
            />
          )}
        </Loaded>
      </Section>
      <ConnectDialog org={org} status={s} open={rotate} onOpenChange={setRotate} rotate />
    </>
  );
}

function Budget({ status: s }: { status: Status }) {
  const rl = s.connection?.rate_limit;
  const limit = rl?.limit ?? null;
  const remaining = rl?.remaining ?? null;
  const used = limit && remaining !== null ? Math.max(0, limit - remaining) : null;
  return (
    <Section
      title={t("rw.budget")}
      actions={rl?.throttled ? <StatusBadge tone="warning" label={t("rw.throttled")} /> : undefined}
    >
      {limit === null || remaining === null ? (
        <p className="text-body text-muted-foreground">{t("rw.budget_unknown")}</p>
      ) : (
        <div className="flex flex-col gap-3">
          <Progress value={used} max={limit} aria-label={t("rw.budget")}>
            <div className="flex items-baseline justify-between gap-4 text-body">
              <span>
                {t("rw.budget_used", {
                  remaining: formatNumber(remaining),
                  limit: formatNumber(limit),
                })}
              </span>
            </div>
            <ProgressTrack>
              <ProgressIndicator />
            </ProgressTrack>
          </Progress>
          <Facts
            items={[
              [t("rw.resets"), <Ago key="r" at={rl?.reset_at} />],
              ...(rl?.paused_until
                ? [
                    [
                      t("rw.throttled"),
                      t("rw.paused_until", { at: formatDateTime(rl.paused_until) }),
                    ] as [string, ReactNode],
                  ]
                : []),
            ]}
          />
        </div>
      )}
    </Section>
  );
}

function UsageCost({ orgId, install }: { orgId: string; install: string }) {
  const [refresh, setRefresh] = useState(false);
  const q = useOpQuery<Usage>("railway_usage.get", {
    org_id: orgId,
    id: install,
    ...(refresh ? { refresh: true } : {}),
  });
  const projects = q.data?.projects ?? [];
  const measurementCols: Column<Measurement>[] = [
    {
      id: "m",
      header: t("rw.measurement"),
      title: (m) => m.measurement ?? undefined,
      cell: (m) => (m.measurement ? enumLabel("rw.meas.", m.measurement) : "—"),
    },
    {
      id: "now",
      header: t("rw.quantity_now"),
      numeric: true,
      cell: (m) =>
        m.current == null
          ? "—"
          : `${formatNumber(Math.round(m.current * 100) / 100)} ${m.unit ?? ""}`,
    },
    {
      id: "est",
      header: t("rw.quantity_estimate"),
      numeric: true,
      className: "max-lg:hidden",
      cell: (m) =>
        m.estimated == null
          ? "—"
          : `${formatNumber(Math.round(m.estimated * 100) / 100)} ${m.unit ?? ""}`,
    },
    { id: "cnow", header: t("rw.cost_now"), numeric: true, cell: (m) => usd(m.current_usd) },
    { id: "cest", header: t("rw.cost_estimate"), numeric: true, cell: (m) => usd(m.estimated_usd) },
  ];
  return (
    <Section
      title={t("rw.usage")}
      wide
      variant="bare"
      actions={
        <Button
          size="sm"
          variant="outline"
          loading={q.isFetching && refresh}
          onClick={() => (refresh ? q.refetch() : setRefresh(true))}
        >
          {t("rw.refresh")}
        </Button>
      }
    >
      <Loaded q={q}>
        {() =>
          projects.length === 0 ? (
            <EmptyState title={t("rw.usage_none")} level={2} />
          ) : (
            <div className="flex flex-col gap-6">
              {projects.map((p) => (
                <div key={p.project_id} className="flex flex-col gap-3">
                  {projects.length > 1 && (
                    <h3 className="font-semibold text-section">{p.project ?? p.project_id}</h3>
                  )}
                  <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
                    <KpiCard
                      label={t("rw.month_so_far")}
                      value={p.current_usd ?? null}
                      format={usd}
                      exact={usd}
                      delta={false}
                    />
                    <KpiCard
                      label={t("rw.month_estimate")}
                      value={p.estimated_usd ?? null}
                      format={usd}
                      exact={usd}
                      delta={false}
                      footer={
                        p.read_at ? t("rw.read_at", { at: formatDateTime(p.read_at) }) : undefined
                      }
                    />
                  </div>
                  <DataGrid
                    id="railway-usage"
                    label={t("rw.usage")}
                    columns={measurementCols}
                    rows={p.measurements ?? []}
                    rowKey={(m) => m.measurement ?? ""}
                    controls={false}
                  />
                  {(p.services?.length ?? 0) > 0 && (
                    <DataGrid
                      id="railway-usage-services"
                      label={t("rw.service_cost")}
                      columns={[
                        {
                          id: "s",
                          header: t("rw.service"),
                          cell: (x) => x.service ?? x.service_id,
                        },
                        {
                          id: "c",
                          header: t("rw.cost_now"),
                          numeric: true,
                          cell: (x) => usd(x.current_usd),
                        },
                      ]}
                      rows={[...(p.services ?? [])].sort(
                        (a, b) => (b.current_usd ?? 0) - (a.current_usd ?? 0),
                      )}
                      rowKey={(x) => x.service_id ?? ""}
                      controls={false}
                    />
                  )}
                </div>
              ))}
            </div>
          )
        }
      </Loaded>
    </Section>
  );
}

const show = (v: unknown) =>
  v === null || v === undefined
    ? "—"
    : typeof v === "boolean"
      ? v
        ? t("rw.on")
        : t("rw.off")
      : typeof v === "string"
        ? enumLabel("rw.policy.", v)
        : String(v);

function Recommended({ orgId }: { orgId: string }) {
  const q = useOpQuery<SettingsCheck>("railway_settings.check", { org_id: orgId });
  const apply = useSave("railway_settings.apply_recommended", undefined, t("rw.applied"));
  const failing = (q.data?.checks ?? []).filter((c) => !c.ok && c.applicable);
  const columns: Column<CheckRow>[] = [
    {
      id: "key",
      header: t("rw.setting"),
      cell: (c) => t(`rw.key.${c.key}` as MessageKey),
      title: (c) => c.field ?? undefined,
    },
    {
      id: "cur",
      header: t("rw.current"),
      cell: (c) => <span className="font-mono text-mono">{show(c.current)}</span>,
    },
    {
      id: "rec",
      header: t("rw.recommended_value"),
      cell: (c) => <span className="font-mono text-mono">{show(c.recommended)}</span>,
    },
    {
      id: "ok",
      header: t("rw.status"),
      className: "w-28",
      cell: (c) =>
        c.ok ? (
          <span className="inline-flex items-center gap-1.5 text-body">
            <CircleCheck className="size-3.5 text-success-foreground" aria-hidden />
            {t("rw.matches")}
          </span>
        ) : (
          <span className="inline-flex items-center gap-1.5 text-body">
            <AlertTriangle className="size-3.5 text-warning-foreground" aria-hidden />
            {t("rw.differs")}
          </span>
        ),
    },
  ];
  return (
    <Section
      title={t("rw.settings_check")}
      variant="bare"
      actions={
        failing.length > 0 && (
          <ConfirmButton
            variant="outline"
            label={t("rw.apply_recommended")}
            title={t("rw.apply_recommended")}
            description={t("rw.apply_recommended_body")}
            confirmLabel={t("rw.apply_recommended")}
            pending={apply.isPending}
            onConfirm={() =>
              apply.mutate({
                org_id: orgId,
                keys: failing.map((c) => c.key).filter((k) => k !== "volume"),
              })
            }
          />
        )
      }
    >
      <Loaded q={q}>
        {(v) => (
          <div className="flex flex-col gap-3">
            {v.config_as_code && (
              <Alert variant="warning">
                <AlertTriangle aria-hidden />
                <AlertDescription>{t("rw.config_as_code")}</AlertDescription>
              </Alert>
            )}
            <DataGrid
              id="railway-settings-check"
              label={t("rw.settings_check")}
              columns={columns}
              rows={v.checks ?? []}
              rowKey={(c) => c.key ?? ""}
              controls={false}
            />
          </div>
        )}
      </Loaded>
    </Section>
  );
}

function Limits({ orgId }: { orgId: string }) {
  const save = useSave("railway_limits.update", undefined, t("rw.limits_saved"));
  const scale = useOpQuery<Out<"railway_scale.get">>("railway_scale.get", { org_id: orgId });
  return (
    <Section title={t("rw.limits")} variant="flush">
      <SettingsForm
        fields={[
          {
            name: "vcpus",
            label: t("rw.vcpus"),
            kind: "number",
            min: 0.5,
            max: 32,
            step: 0.5,
            placeholder: "2",
          },
          {
            name: "memory_gb",
            label: t("rw.memory_gb"),
            kind: "number",
            min: 0.5,
            max: 32,
            step: 0.5,
            placeholder: "4",
          },
        ]}
        value={{}}
        pending={save.isPending}
        hint={
          scale.data?.max_replicas
            ? t("rw.max_replicas", { n: scale.data.max_replicas })
            : undefined
        }
        onSave={(v) => save.mutate({ org_id: orgId, ...v })}
      />
    </Section>
  );
}

function Extras({ org, status: s }: { org: MeOrg; status: Status }) {
  const id = s.connection?.id ?? "";
  const events = useSave("railway_events.register", undefined, t("rw.events_registered"));
  const tracing = useSave("railway_tracing.preset", undefined, t("rw.export_created"));
  const rows: [string, ReactNode][] = [
    [
      t("rw.deploy_events"),
      <Button
        key="e"
        size="sm"
        variant="outline"
        loading={events.isPending}
        onClick={() => events.mutate({ org_id: org.id, id })}
      >
        {t("rw.register_events")}
      </Button>,
    ],
  ];
  if (s.railway?.tracing)
    rows.push([
      t("rw.tracing_preset"),
      <Button
        key="t"
        size="sm"
        variant="outline"
        loading={tracing.isPending}
        onClick={() => tracing.mutate({ org_id: org.id })}
      >
        {t("rw.create_export")}
      </Button>,
    ]);
  return (
    <Section title={t("rw.extras")}>
      <ul className="flex flex-col gap-3">
        {rows.map(([label, action]) => (
          <li key={label} className="flex items-center justify-between gap-4 text-body">
            {label}
            {action}
          </li>
        ))}
      </ul>
    </Section>
  );
}

function Detection({ status: s }: { status: Status }) {
  const r = s.railway ?? {};
  const pre = s.preflight ?? [];
  return (
    <Section title={t("rw.detection")} wide>
      <div className="grid gap-6 lg:grid-cols-2">
        <Facts
          items={[
            [t("rw.service"), r.service_name ?? mono(r.service_id)],
            [t("rw.replica"), mono(r.replica_id), true],
            [t("rw.region"), <Region key="r" id={r.region} />],
            [t("rw.deployment"), mono(r.deployment_id), true],
            [t("rw.private_domain"), mono(r.private_domain), true],
            [t("rw.public_domain"), mono(r.public_domain), true],
            [
              t("rw.volume"),
              r.volume_name ? `${r.volume_name} · ${r.volume_mount_path ?? ""}` : "—",
            ],
            [t("rw.tracing"), r.tracing ? t("rw.on") : t("rw.off")],
            [t("rw.strategy"), s.strategy?.effective ?? "—"],
          ]}
        />
        <div className="flex min-w-0 flex-col gap-4">
          {(s.adaptations?.length ?? 0) > 0 && (
            <div className="flex flex-col gap-2">
              <h3 className="font-medium text-meta text-muted-foreground">{t("rw.adaptations")}</h3>
              <ul className="flex flex-col gap-1.5">
                {s.adaptations?.map((a) => (
                  <li key={a.key} className="flex items-start gap-2 text-body">
                    <Info className="mt-0.5 size-3.5 shrink-0 text-muted-foreground" aria-hidden />
                    {a.detail}
                  </li>
                ))}
              </ul>
            </div>
          )}
          {pre.length > 0 && (
            <div className="flex flex-col gap-2">
              <h3 className="font-medium text-meta text-muted-foreground">{t("rw.preflight")}</h3>
              <ul className="flex flex-col gap-1.5">
                {pre.map((p) => (
                  <li key={p.check} className="flex items-start gap-2 text-body">
                    {p.level === "refuse" ? (
                      <CircleX
                        className="mt-0.5 size-3.5 shrink-0 text-destructive-foreground"
                        aria-hidden
                      />
                    ) : (
                      <AlertTriangle
                        className="mt-0.5 size-3.5 shrink-0 text-warning-foreground"
                        aria-hidden
                      />
                    )}
                    {p.message}
                  </li>
                ))}
              </ul>
            </div>
          )}
        </div>
      </div>
    </Section>
  );
}

function OAuthApp({ orgId }: { orgId: string }) {
  const q = useOpQuery<Out<"railway_oauth.get">>("railway_oauth.get", { org_id: orgId });
  const save = useSave("railway_oauth.update", undefined, t("rw.oauth_saved"));
  const [removing, setRemoving] = useState(false);
  return (
    <Section
      title={t("rw.oauth_app")}
      variant="flush"
      actions={
        q.data?.configured ? (
          <>
            <Menu>
              <MenuTrigger
                render={<Button size="icon-xs" variant="ghost" aria-label={t("rw.oauth_app")} />}
              >
                <MoreHorizontal aria-hidden />
              </MenuTrigger>
              <MenuPopup align="end">
                <MenuItem variant="destructive" onClick={() => setRemoving(true)}>
                  {t("rw.remove_app")}
                </MenuItem>
              </MenuPopup>
            </Menu>
            <ConfirmDialog
              open={removing}
              onOpenChange={setRemoving}
              title={t("rw.remove_app")}
              description={t("rw.remove_app_body")}
              confirmLabel={t("rw.remove_app")}
              pending={save.isPending}
              onConfirm={() => save.mutate({ org_id: orgId, client_id: null })}
            />
          </>
        ) : undefined
      }
    >
      <Loaded q={q}>
        {(v) => (
          <SettingsForm
            key={JSON.stringify(v)}
            fields={[
              { name: "client_id", label: t("rw.client_id"), kind: "text" },
              { name: "client_secret", label: t("rw.client_secret"), kind: "secret" },
              {
                name: "scopes",
                label: t("rw.scopes"),
                kind: "text",
                wide: true,
                placeholder: "openid email offline_access workspace:viewer project:member",
              },
            ]}
            value={{ client_id: v.client_id ?? "", scopes: (v.scopes ?? []).join(" ") }}
            pending={save.isPending}
            hint={
              v.redirect_uri ? (
                <span className="flex min-w-0 items-center gap-2">
                  {t("rw.redirect_uri")}
                  <CopyValue value={v.redirect_uri} label={t("rw.redirect_uri")} />
                </span>
              ) : undefined
            }
            onSave={({ scopes, ...rest }) =>
              save.mutate({
                org_id: orgId,
                ...rest,
                ...(typeof scopes === "string"
                  ? { scopes: scopes.split(/[\s,]+/).filter(Boolean) }
                  : {}),
              })
            }
          />
        )}
      </Loaded>
    </Section>
  );
}
