// `/admin/network` (12 §3.5): trusted proxies and CDN presets over proxy_settings.get / update / refresh_ranges,
// with the caller's own request as Ket resolved it (the /_ket/whoami answer the Op embeds as `request`).
import type { Schemas } from "@ket/api";
import type { ReactNode } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { StatusBadge as Status } from "@/components/status-badge";
import { useOpQuery } from "@/lib/api";
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { settingField } from "./admin";
import { ConfirmButton, Facts, Loaded, Section, SettingsForm, useSave } from "./kit";

type Proxy = Schemas["ProxySettingsOutput"];
type Preset = NonNullable<Proxy["presets"]>[number];

const mono = (v: string | null | undefined) =>
  v ? <span className="font-mono text-mono [overflow-wrap:anywhere]">{v}</span> : "—";

function Request({ r }: { r: NonNullable<Proxy["request"]> }) {
  const geo = Object.entries(r.geo ?? {});
  return (
    <Facts
      items={[
        [t("admin.client_ip"), mono(r.client_ip)],
        [t("admin.peer"), mono(r.peer)],
        [
          t("admin.trusted"),
          r.trusted ? (
            <Status key="trusted" status="ok" label={r.preset ?? t("admin.trusted_listed")} />
          ) : (
            <Status key="trusted" tone="neutral" label={t("admin.not_trusted")} />
          ),
        ],
        [t("admin.client_header"), mono(r.header)],
        [t("admin.scheme"), r.scheme ?? "—"],
        ...geo.map(([k, v]): [string, ReactNode] => [t(`admin.geo.${k}` as MessageKey), String(v)]),
      ]}
    />
  );
}

function Presets({ presets }: { presets: Preset[] }) {
  const columns: Column<Preset>[] = [
    {
      id: "name",
      header: t("admin.preset"),
      cell: (p) => <span className="font-mono text-mono">{p.name}</span>,
    },
    {
      id: "state",
      header: t("settings.status"),
      cell: (p) =>
        p.error ? (
          <Status status="failed" label={p.error} />
        ) : p.active ? (
          <Status status="ok" label={t("admin.preset_active")} />
        ) : (
          <Status tone="neutral" label={t("admin.preset_off")} />
        ),
    },
    {
      id: "ranges",
      header: t("admin.ranges"),
      numeric: true,
      cell: (p) => formatNumber(p.ranges ?? 0),
    },
    {
      id: "source",
      header: t("admin.range_source"),
      cell: (p) => t(`admin.range_source.${p.source ?? "fixed"}` as "admin.range_source.fixed"),
    },
    {
      id: "fetched",
      header: t("admin.last_refresh"),
      title: (p) => p.fetched_at ?? undefined,
      cell: (p) => (p.fetched_at ? formatAgo(p.fetched_at) : "—"),
    },
    {
      id: "headers",
      header: t("admin.client_headers"),
      defaultHidden: true,
      cell: (p) => (
        <span className="font-mono text-mono">{(p.headers ?? []).join(", ") || "—"}</span>
      ),
    },
  ];
  return (
    <DataGrid
      id="admin-network-presets"
      label={t("admin.presets")}
      columns={columns}
      rows={presets}
      rowKey={(p) => p.name ?? ""}
      controls={false}
    />
  );
}

export function Network({ orgId }: { orgId: string }) {
  const q = useOpQuery<Proxy>("proxy_settings.get", { org_id: orgId }, { staleTime: 0 });
  const save = useSave("proxy_settings.update");
  const refresh = useSave("proxy_settings.refresh_ranges", undefined, t("admin.ranges_refreshed"));
  return (
    <Loaded q={q}>
      {(v) => {
        const settings = v.settings ?? [];
        return (
          <>
            {v.request && (
              <Section title={t("admin.your_request")}>
                <Request r={v.request} />
              </Section>
            )}
            <Section title={t("admin.effective")}>
              <Facts
                items={[
                  [t("admin.client_headers"), mono((v.client_ip_headers ?? []).join(" → "))],
                  [t("admin.geo_mapping"), `${v.geo_headers ?? "auto"} · ${v.geo_source ?? ""}`],
                  [t("admin.trusted_cidrs"), mono((v.trusted_cidrs ?? []).join(", ") || null)],
                  ...(v.deprecated_alias
                    ? [
                        [
                          t("admin.deprecated"),
                          <Status key="alias" tone="warning" label={t("admin.deprecated_alias")} />,
                        ] as [string, ReactNode],
                      ]
                    : []),
                ]}
              />
            </Section>
            <Section
              title={t("admin.presets")}
              variant="bare"
              actions={
                v.auto_update && (
                  <ConfirmButton
                    variant="outline"
                    label={t("admin.refresh_ranges")}
                    title={t("admin.refresh_ranges")}
                    description={t("admin.refresh_ranges_body")}
                    confirmLabel={t("admin.refresh_ranges")}
                    pending={refresh.isPending}
                    onConfirm={() => refresh.mutate({ org_id: orgId })}
                  />
                )
              }
            >
              <Presets presets={v.presets ?? []} />
            </Section>
            <Section title={t("admin.proxy_settings")}>
              <SettingsForm
                key={JSON.stringify(settings)}
                fields={settings.map(settingField)}
                value={Object.fromEntries(settings.map((s) => [s.key, s.value]))}
                pending={save.isPending}
                onSave={(changes) =>
                  save.mutate({
                    org_id: orgId,
                    ...Object.fromEntries(
                      Object.entries(changes).map(([k, x]) => [
                        k,
                        Array.isArray(x) && x.length === 0 ? null : x,
                      ]),
                    ),
                  })
                }
              />
            </Section>
          </>
        );
      }}
    </Loaded>
  );
}
