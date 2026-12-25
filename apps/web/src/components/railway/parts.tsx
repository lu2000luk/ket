// Shared parts of Instance settings → Railway (27 §24, #575): the page frame with its tabs, the status query every
// tab reads (detection and the instance connection), region labels and the badges of scale changes.
import { Link } from "@tanstack/react-router";
import type { ReactNode } from "react";
import type { PageTab } from "@/components/page";
import { SettingsPage } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import type { Status } from "@/lib/railway";
import { regionName } from "@/lib/railway-nodes";

export function useRailwayStatus(orgId: string, enabled = true) {
  return useOpQuery<Status>("railway.status", { org_id: orgId }, { staleTime: 15_000, enabled });
}

const TABS: [MessageKey, string][] = [
  ["rw.tab_overview", "/admin/railway"],
  ["rw.tab_services", "/admin/railway/services"],
  ["rw.tab_cluster", "/admin/railway/cluster"],
  ["rw.tab_scale", "/admin/railway/scale"],
  ["rw.tab_autoscale", "/admin/railway/autoscale"],
];

/**
 * The Railway page: title, the tabs (only Overview until a connection exists, since the rest read Railway through
 * it), then `children(status)`. Off Railway and unconnected it says so in one line.
 */
export function RailwayPage({
  orgId,
  actions,
  needsConnection = true,
  children,
}: {
  orgId: string;
  actions?: (s: Status) => ReactNode;
  /** false on the Overview tab, which shows the banner and the connect flow without one */
  needsConnection?: boolean;
  children: (s: Status) => ReactNode;
}) {
  const q = useRailwayStatus(orgId);
  const s = q.data;
  const tabs: PageTab[] = TABS.filter((_, i) => i === 0 || q.isPending || !!s?.connection).map(
    ([k, href], i) => ({
      label: t(k),
      href,
      exact: i === 0,
    }),
  );
  return (
    <SettingsPage
      loading={q.isPending}
      title={t("rw.title")}
      meta={s?.railway?.project_name ? railwayMeta(s) : undefined}
      tabs={tabs.length > 1 ? tabs : undefined}
      actions={s ? actions?.(s) : undefined}
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : !s ? (
        <div className="col-span-full flex flex-col gap-4">
          <Skeleton className="h-24 w-full" />
          <Skeleton className="h-48 w-full" />
        </div>
      ) : !s.detected && !s.connection ? (
        <EmptyState title={t("rw.not_on_railway")} />
      ) : needsConnection && !s.connection ? (
        <EmptyState
          title={t("rw.banner_title")}
          action={
            <Button variant="outline" render={<Link to="/admin/railway" />}>
              {t("rw.connect")}
            </Button>
          }
        />
      ) : (
        children(s)
      )}
    </SettingsPage>
  );
}

function railwayMeta(s: Status) {
  const r = s.railway;
  return [r?.project_name, r?.environment_name, r?.service_name].filter(Boolean).join(" · ");
}

/** A region by city name with its id on hover; the id alone when unknown. */
export function Region({ id }: { id: string | null | undefined }) {
  if (!id) return <span className="text-muted-foreground">—</span>;
  const name = regionName(id);
  return <span title={name === id ? undefined : id}>{name}</span>;
}

const CHANGE_TONE: Record<string, Tone> = {
  pending: "neutral",
  applying: "info",
  waiting: "info",
  done: "success",
  failed: "error",
  rolled_back: "neutral",
};

export function ChangeState({ state }: { state: string | null | undefined }) {
  if (!state) return <StatusBadge status={null} />;
  return (
    <StatusBadge
      tone={CHANGE_TONE[state] ?? "neutral"}
      label={t(`rw.state.${state}` as MessageKey)}
    />
  );
}

const CONNECTION_TONE: Record<string, Tone> = {
  ok: "success",
  degraded: "warning",
  failing: "error",
  disabled: "neutral",
  unknown: "neutral",
};

export function ConnectionState({ status }: { status: string | null | undefined }) {
  return (
    <StatusBadge
      tone={CONNECTION_TONE[status ?? "unknown"] ?? "neutral"}
      status={status ?? "unknown"}
    />
  );
}

/** "RUNNING" → a badge "Running" with Railway's status tone. */
export function RailwayStatusBadge({ status }: { status: string | null | undefined }) {
  if (!status) return <span className="text-muted-foreground">—</span>;
  const tone: Tone = /^(RUNNING|SUCCESS)$/.test(status)
    ? "success"
    : /^(CRASHED|FAILED|UNRESPONSIVE)$/.test(status)
      ? "error"
      : /^(INITIALIZING|RESTARTING|BUILDING|DEPLOYING|QUEUED|WAITING)$/.test(status)
        ? "info"
        : "neutral";
  const label = status.charAt(0) + status.slice(1).toLowerCase().replaceAll("_", " ");
  return <StatusBadge tone={tone} label={label} />;
}

/** A mono id shortened to 8 characters with the full id on hover. */
export function ShortId({ id }: { id: string | null | undefined }) {
  if (!id) return <span className="text-muted-foreground">—</span>;
  return (
    <span className="font-mono text-mono" title={id}>
      {id.slice(0, 8)}
    </span>
  );
}
