// The generated Grafana dashboards of one env on a grafana install with dashboard_sink (26 §17): data source
// provisioning, generate (with the product metrics the ai and scripts dashboards read), sync, drift policy, detach,
// delete and the last drift's changed paths.
import type { Schemas } from "@ket/api";
import { Ellipsis, RefreshCw, Trash2, Unlink } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { Ago, ConfirmDialog, Section, useSave } from "./kit";

type Dash = Schemas["GrafanaDashboard"];
type Preview = Schemas["GrafanaDashboardsPreviewOutput"];
type Change = { path?: string; ket?: unknown; grafana?: unknown };

const POLICIES = ["overwrite", "keep_theirs", "copy"] as const;
const policyLabel = (p: string) => t(`grafana.policy.${p}` as MessageKey) ?? p;
const stateLabel = (s: string | undefined) =>
  s ? (t(`grafana.state.${s}` as MessageKey) ?? s) : "—";
const show = (v: unknown) =>
  v === undefined || v === null ? "—" : typeof v === "string" ? v : JSON.stringify(v);

export function GrafanaDashboards({
  envId,
  install,
  canWrite,
}: {
  envId: string;
  /** the install's name */
  install: string;
  canWrite: boolean;
}) {
  const input = { env_id: envId, integration: install };
  const list = useOpPages<Schemas["GrafanaDashboardsListOutput"]>("grafana_dashboards.list", {
    ...input,
    limit: 50,
  });
  const refetch = () => void list.refetch();
  const provision = useSave(
    "grafana_dashboards.provision_datasources",
    undefined,
    t("grafana.provisioned"),
  );
  const sync = useSave("grafana_dashboards.sync", refetch, t("grafana.synced"));
  const update = useSave("grafana_dashboards.update", refetch);
  const detach = useSave("grafana_dashboards.detach", refetch, t("grafana.detached"));
  const remove = useSave("grafana_dashboards.delete", refetch, t("grafana.deleted"));
  const [generating, setGenerating] = useState(false);
  const [drift, setDrift] = useState<Dash | null>(null);
  const rows = list.data?.pages.flatMap((p) => p.dashboards ?? []);

  const columns: Column<Dash>[] = [
    {
      id: "title",
      header: t("grafana.dashboard"),
      cell: (d) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{d.title}</span>
          <span className="truncate font-mono text-muted-foreground text-xs">{d.uid}</span>
        </span>
      ),
    },
    {
      id: "state",
      header: t("grafana.state"),
      title: (d) => d.last_error ?? undefined,
      cell: (d) => <StatusBadge status={d.state} label={stateLabel(d.state)} />,
    },
    {
      id: "policy",
      header: t("grafana.policy"),
      cell: (d) =>
        canWrite ? (
          <Select
            items={POLICIES.map((p) => ({ value: p, label: policyLabel(p) }))}
            value={d.policy ?? "overwrite"}
            onValueChange={(v) => update.mutate({ env_id: envId, id: d.id, policy: String(v) })}
          >
            <SelectTrigger
              size="sm"
              className="w-36"
              aria-label={t("grafana.policy_of", { name: d.title ?? "" })}
            >
              <SelectValue />
            </SelectTrigger>
            <SelectPopup>
              {POLICIES.map((p) => (
                <SelectItem key={p} value={p}>
                  {policyLabel(p)}
                </SelectItem>
              ))}
            </SelectPopup>
          </Select>
        ) : (
          policyLabel(d.policy ?? "overwrite")
        ),
    },
    {
      id: "version",
      header: t("grafana.version"),
      numeric: true,
      cell: (d) =>
        d.last_pushed_version == null
          ? "—"
          : d.grafana_version != null && d.grafana_version !== d.last_pushed_version
            ? `${d.last_pushed_version} → ${d.grafana_version}`
            : String(d.last_pushed_version),
    },
    {
      id: "pushed",
      header: t("grafana.pushed"),
      cell: (d) => (d.last_pushed_at ? <Ago at={d.last_pushed_at} /> : "—"),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("grafana.actions")}</span>,
      label: t("grafana.actions"),
      sticky: true,
      cell: (d) => (
        <span className="flex justify-end gap-1">
          {d.drift && (
            <Button size="sm" variant="ghost" onClick={() => setDrift(d)}>
              {t("grafana.changes")}
            </Button>
          )}
          {canWrite && (
            <RowMenu
              d={d}
              onSync={() => sync.mutate({ env_id: envId, id: d.id })}
              onDetach={() => detach.mutate({ env_id: envId, id: d.id })}
              onDelete={() => remove.mutate({ env_id: envId, id: d.id })}
            />
          )}
        </span>
      ),
    },
  ];

  return (
    <Section
      title={t("grafana.dashboards")}
      variant="bare"
      actions={
        canWrite && (
          <>
            <Button
              variant="outline"
              loading={provision.isPending}
              onClick={() => provision.mutate(input)}
            >
              {t("grafana.provision")}
            </Button>
            {(rows?.length ?? 0) > 0 && (
              <Button variant="outline" loading={sync.isPending} onClick={() => sync.mutate(input)}>
                {t("grafana.sync_all")}
              </Button>
            )}
            <Button onClick={() => setGenerating(true)}>{t("grafana.generate")}</Button>
          </>
        )
      }
    >
      {list.isError && !list.data ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="grafana-dashboards"
          label={t("grafana.dashboards")}
          columns={columns}
          rows={rows}
          paging={list}
          loading={list.isPending}
          rowKey={(d) => d.id ?? ""}
          controls={false}
          empty={<EmptyState title={t("grafana.none")} level={2} />}
        />
      )}
      {generating && (
        <GenerateSheet
          input={input}
          onClose={() => setGenerating(false)}
          onDone={() => {
            setGenerating(false);
            refetch();
          }}
        />
      )}
      <DriftSheet d={drift} onClose={() => setDrift(null)} />
    </Section>
  );
}

function RowMenu({
  d,
  onSync,
  onDetach,
  onDelete,
}: {
  d: Dash;
  onSync: () => void;
  onDetach: () => void;
  onDelete: () => void;
}) {
  const [confirm, setConfirm] = useState(false);
  const name = d.title ?? "";
  return (
    <>
      <Menu>
        <MenuTrigger
          render={
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label={t("grafana.actions_of", { name })}
              title={t("grafana.actions")}
            />
          }
        >
          <Ellipsis aria-hidden />
        </MenuTrigger>
        <MenuPopup align="end">
          <MenuItem onClick={onSync}>
            <RefreshCw aria-hidden />
            {t("grafana.sync")}
          </MenuItem>
          {d.state !== "detached" && (
            <MenuItem onClick={onDetach}>
              <Unlink aria-hidden />
              {t("grafana.detach")}
            </MenuItem>
          )}
          <MenuItem variant="destructive" onClick={() => setConfirm(true)}>
            <Trash2 aria-hidden />
            {t("settings.delete")}
          </MenuItem>
        </MenuPopup>
      </Menu>
      <ConfirmDialog
        open={confirm}
        onOpenChange={setConfirm}
        title={t("grafana.delete_title")}
        description={t("grafana.delete_body", { name })}
        confirmLabel={t("settings.delete")}
        onConfirm={onDelete}
        destructive
      />
    </>
  );
}

function GenerateSheet({
  input,
  onClose,
  onDone,
}: {
  input: { env_id: string; integration: string };
  onClose: () => void;
  onDone: () => void;
}) {
  const preview = useOpQuery<Preview>("grafana_dashboards.preview", input);
  const generate = useSave<Schemas["GrafanaDashboardsGenerateOutput"]>(
    "grafana_dashboards.generate",
    onDone,
    null,
  );
  const [metrics, setMetrics] = useState(true);
  const p = preview.data;
  const missing = (p?.product_metrics ?? []).filter((m) => !m.exists);
  const adding = missing.reduce((n, m) => n + (m.estimate ?? 0), 0);
  const over = p?.env_cap != null && (p.env_series ?? 0) + adding > p.env_cap;
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:36rem]">
        <SheetHeader>
          <SheetTitle>{t("grafana.generate")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-5">
          {preview.isError ? (
            <QueryError error={preview.error} retry={() => preview.refetch()} className="" />
          ) : !p ? (
            <p className="text-muted-foreground">{t("grafana.loading")}</p>
          ) : (
            <>
              <ul className="flex flex-col divide-y divide-border rounded-lg border">
                {(p.dashboards ?? []).map((d) => (
                  <li
                    key={d.key}
                    className="flex items-center justify-between gap-3 px-3 py-2 text-body"
                  >
                    <span className="truncate">{d.title}</span>
                    {d.exists ? (
                      <StatusBadge status={d.state} label={stateLabel(d.state ?? undefined)} />
                    ) : (
                      <span className="text-muted-foreground">{t("grafana.new")}</span>
                    )}
                  </li>
                ))}
              </ul>
              {missing.length > 0 && (
                <div className="flex flex-col gap-2">
                  <Label className="flex items-start gap-2">
                    <Checkbox checked={metrics} onCheckedChange={(v) => setMetrics(v === true)} />
                    <span className="flex flex-col gap-1">
                      <span>
                        {t("grafana.create_metrics", { n: formatNumber(missing.length) })}
                      </span>
                      <span className="font-normal text-muted-foreground">
                        {t("grafana.metrics_series", {
                          adding: formatNumber(adding),
                          used: formatNumber(p.env_series ?? 0),
                          cap: formatNumber(p.env_cap ?? 0),
                        })}
                      </span>
                    </span>
                  </Label>
                  <p className="font-mono text-muted-foreground text-xs">
                    {missing.map((m) => m.family).join(", ")}
                  </p>
                  {metrics && over && (
                    <p className="text-destructive-foreground text-body">{t("grafana.over_cap")}</p>
                  )}
                </div>
              )}
            </>
          )}
        </SheetBody>
        <SheetFooter>
          <Button variant="ghost" onClick={onClose}>
            {t("common.cancel")}
          </Button>
          <Button
            loading={generate.isPending}
            disabled={!p}
            onClick={() =>
              generate.mutate({ ...input, create_metrics: metrics && missing.length > 0 })
            }
          >
            {t("grafana.generate")}
          </Button>
        </SheetFooter>
      </SheetPopup>
    </Sheet>
  );
}

function DriftSheet({ d, onClose }: { d: Dash | null; onClose: () => void }) {
  const drift = (d?.drift ?? {}) as Record<string, unknown>;
  const changes = (drift.changes as Change[] | undefined) ?? [];
  return (
    <Sheet open={d !== null} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:40rem]">
        <SheetHeader>
          <SheetTitle>{d?.title}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-4">
          <p className="text-body">
            {t(`grafana.resolution.${String(drift.resolution ?? "overwritten")}` as MessageKey, {
              from: show(drift.pushed_version),
              to: show(drift.grafana_version),
              uid: show(drift.original_uid),
            })}
          </p>
          {typeof drift.detected_at === "string" && (
            <p className="text-muted-foreground text-body">
              <Ago at={drift.detected_at} />
            </p>
          )}
          <table className="w-full table-fixed text-body">
            <thead className="text-left text-muted-foreground">
              <tr>
                <th className="w-2/5 py-1 font-medium">{t("grafana.path")}</th>
                <th className="py-1 font-medium">{t("grafana.ket")}</th>
                <th className="py-1 font-medium">{t("grafana.grafana")}</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-border">
              {changes.map((c) => (
                <tr key={c.path} className="align-top">
                  <td className="break-all py-1.5 pr-3 font-mono text-xs">{c.path}</td>
                  <td className="break-all py-1.5 pr-3 font-mono text-xs">{show(c.ket)}</td>
                  <td className="break-all py-1.5 font-mono text-xs">{show(c.grafana)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}
