// Cloudflare → Overview (28 §8, §12, #588): the connection, this environment's destinations with their delivery state
// from both sides, the ones at Cloudflare Ket does not manage yet, and everything Ket created there with "Remove from
// Cloudflare". Without a connection, the pasted destinations alone; without anything, the way in.
import { KeyRound, RefreshCw, Trash2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { Ago, ConfirmButton, Facts, Loaded, Section, useSave } from "@/components/settings/kit";
import { EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type Destination, datasetLabel, type Status } from "@/lib/cloudflare";
import { useOpAll } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { DestinationSheet } from "./destination-sheet";
import type { CfContext } from "./page";
import { ConnectionBadge, DeliveryBadge, type DestinationsPage, Middle } from "./parts";
import { ReplaceToken } from "./token";

export function CloudflareOverview({ c }: { c: CfContext }) {
  const status = useOpQuery<Status>(
    "cloudflare.status",
    { ...c.scope, id: c.install?.id },
    { enabled: !!c.install },
  );
  const destinations = useOpAll<DestinationsPage>("cloudflare_destinations.list", {
    env_id: c.env.id,
    limit: 200,
  });
  const rows = destinations.data?.destinations;
  if (!c.install && rows?.length === 0)
    return (
      <EmptyState
        title={t("cf.empty")}
        firstRun
        action={c.mint && <Button onClick={() => c.connect()}>{t("cf.connect_cloudflare")}</Button>}
      />
    );
  return (
    <>
      {c.install && <Loaded q={status}>{(s) => <ConnectionCard c={c} s={s} />}</Loaded>}
      <Destinations c={c} q={destinations} />
      {c.install && c.admin && <Unmanaged c={c} />}
      {status.data && <Created c={c} s={status.data} />}
    </>
  );
}

function ConnectionCard({ c, s }: { c: CfContext; s: Status }) {
  const i = s.connection ?? {};
  const [replacing, setReplacing] = useState(false);
  const check = useSave("integrations.check_now", undefined, t("integrations.check_done"));
  const paused = i.rate_limit?.paused_until;
  return (
    <Section
      title={t("cf.connection")}
      wide
      actions={
        <>
          {c.write && (
            <Button
              size="sm"
              variant="outline"
              loading={check.isPending}
              onClick={() => check.mutate({ ...c.scope, id: i.id })}
            >
              <RefreshCw aria-hidden />
              {t("integrations.check_now")}
            </Button>
          )}
          {c.admin && (
            <Button size="sm" variant="outline" onClick={() => setReplacing(true)}>
              <KeyRound aria-hidden />
              {t("cf.replace_token")}
            </Button>
          )}
        </>
      }
    >
      <Facts
        items={[
          [t("cf.status"), <ConnectionBadge key="s" status={i.status} />],
          ...(i.last_error
            ? [
                [
                  t("cf.why"),
                  <span key="e" className="text-destructive-foreground">
                    {i.last_error}
                  </span>,
                ] as [string, React.ReactNode],
              ]
            : []),
          [
            t("cf.token"),
            i.token_kind
              ? t(i.token_kind === "account" ? "cf.token_account" : "cf.token_user")
              : "—",
          ],
          [
            (i.account_ids?.length ?? 0) === 1 ? t("cf.account") : t("cf.accounts"),
            <span key="a" className="flex flex-col font-mono text-mono">
              {(i.account_ids ?? []).map((id) => (
                <span key={id} className="break-all">
                  {id}
                </span>
              ))}
            </span>,
          ],
          [t("cf.last_check"), <Ago key="c" at={i.last_check_at} />],
          [
            t("cf.api_limit"),
            paused
              ? t("cf.paused_until", { at: formatDateTime(paused) })
              : i.rate_limit?.remaining == null
                ? "—"
                : t("cf.requests_left", { n: formatNumber(i.rate_limit.remaining) }),
          ],
        ]}
      />
      <ReplaceToken
        orgId={c.org.id}
        connection={i.id ?? ""}
        open={replacing}
        onOpenChange={setReplacing}
      />
    </Section>
  );
}

const MODE: Record<string, MessageKey> = {
  paste: "cf.mode_short_paste",
  api: "cf.mode_short_api",
  tail: "cf.mode_short_tail",
};

function Destinations({
  c,
  q,
}: {
  c: CfContext;
  q: ReturnType<typeof useOpAll<DestinationsPage>>;
}) {
  const [open, setOpen] = useState<string | null>(null);
  // the delete dialog says what stays at Cloudflare; it needs the row, so it is not the menu's own confirmation
  const [deleting, setDeleting] = useState<Destination | null>(null);
  const remove = useOpMutation("cloudflare_destinations.delete", {
    onSuccess: () => {
      toast.success(t("cf.destination_deleted"));
      setOpen(null);
    },
    onError: (e) => toast.error(e),
  });
  const rows = q.data?.destinations;
  const columns: Column<Destination>[] = [
    {
      id: "name",
      header: t("cf.destination"),
      className: "min-w-48",
      title: (d) => d.name,
      cell: (d) => (
        <TwoLine
          primary={<span className="font-mono text-mono">{d.name}</span>}
          secondary={[
            t(d.signal === "logs" ? "cf.signal_logs" : "cf.signal_traces"),
            t(MODE[d.mode ?? "paste"]),
          ].join(" · ")}
        />
      ),
    },
    {
      id: "delivery",
      header: t("cf.delivery"),
      title: (d) => d.delivery?.reason ?? undefined,
      cell: (d) => <DeliveryBadge delivery={d.delivery} />,
    },
    {
      id: "last",
      header: t("cf.last_delivery"),
      cell: (d) => <Ago at={d.last_delivery_at} />,
    },
    {
      id: "items",
      header: t("cf.items"),
      numeric: true,
      cell: (d) => formatNumber(d.counters?.items ?? 0),
    },
    {
      id: "workers",
      header: t("cf.workers"),
      numeric: true,
      className: "max-lg:hidden",
      cell: (d) => (d.mode === "paste" ? "—" : formatNumber(d.cloudflare?.workers?.length ?? 0)),
    },
  ];
  return (
    <Section title={t("cf.destinations")} variant="bare">
      <DataGrid
        id="cloudflare-destinations"
        label={t("cf.destinations")}
        lines={2}
        columns={columns}
        rows={rows}
        loading={q.isPending}
        rowKey={(d) => d.id ?? ""}
        controls={false}
        onOpen={(d) => setOpen(d.id ?? null)}
        rowActions={(d) => [
          copyAction("name", t("cf.copy_name"), d.name ?? ""),
          copyAction("endpoint", t("cf.copy_endpoint"), d.endpoint ?? ""),
          c.remove &&
            c.manages(d.integration_id) && {
              id: "delete",
              label: t("settings.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: "dialog",
              onSelect: () => setDeleting(d),
            },
        ]}
        empty={
          <EmptyState
            title={t("cf.no_destinations")}
            level={2}
            action={
              c.mint && (
                <Button
                  onClick={() =>
                    c.connect(c.conn && c.admin ? { step: "destinations" } : undefined)
                  }
                >
                  {t("cf.create_destinations")}
                </Button>
              )
            }
          />
        }
      />
      <DestinationSheet
        c={c}
        d={rows?.find((d) => d.id === open) ?? null}
        onClose={() => setOpen(null)}
      />
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("cf.delete_destination_title", { name: deleting?.name ?? "" })}
        description={t(
          deleting?.mode === "paste" ? "cf.delete_destination_paste" : "cf.delete_destination_api",
        )}
        confirmLabel={t("settings.delete")}
        destructive
        onConfirm={() => remove.mutate({ env_id: c.env.id, id: deleting?.id })}
      />
    </Section>
  );
}

/** Destinations Cloudflare has and Ket does not manage: taking one over keeps its name and Workers. */
function Unmanaged({ c }: { c: CfContext }) {
  const q = useOpQuery<DestinationsPage>("cloudflare_destinations.list", {
    env_id: c.env.id,
    integration: c.install?.id,
    limit: 200,
  });
  const adopt = useSave("cloudflare_destinations.adopt", undefined, t("cf.adopted"));
  const rows = (q.data?.unmanaged ?? []).filter((u) => u.signal);
  if (rows.length === 0) return null;
  return (
    <Section title={t("cf.unmanaged")} variant="bare">
      <DataGrid
        id="cloudflare-unmanaged"
        label={t("cf.unmanaged")}
        controls={false}
        columns={[
          {
            id: "name",
            header: t("cf.destination"),
            title: (u) => u.name,
            className: "min-w-48",
            cell: (u) => <span className="font-mono text-mono">{u.name}</span>,
          },
          {
            id: "signal",
            header: t("cf.signals"),
            cell: (u) => t(u.signal === "logs" ? "cf.signal_logs" : "cf.signal_traces"),
          },
          {
            id: "workers",
            header: t("cf.workers"),
            numeric: true,
            cell: (u) => formatNumber(u.workers?.length ?? 0),
          },
          {
            id: "adopt",
            header: "",
            label: t("cf.adopt"),
            sticky: true,
            hideable: false,
            className: "w-28 text-end",
            cell: (u) =>
              c.mint && (
                <ConfirmButton
                  label={t("cf.adopt")}
                  ariaLabel={t("cf.adopt_name", { name: u.name ?? "" })}
                  title={t("cf.adopt_title", { name: u.name ?? "" })}
                  description={t("cf.adopt_body")}
                  variant="outline"
                  size="xs"
                  pending={adopt.isPending && adopt.variables?.name === u.name}
                  onConfirm={() =>
                    adopt.mutate({
                      env_id: c.env.id,
                      integration: c.install?.id,
                      name: u.name,
                      account_id: u.account_id,
                    })
                  }
                />
              ),
          },
        ]}
        rows={rows}
        rowKey={(u) => `${u.account_id}/${u.name}`}
      />
    </Section>
  );
}

interface CreatedRow {
  key: string;
  type: "destination" | "logpush_job" | "worker";
  name: string;
  env?: string;
  state: React.ReactNode;
}

function Created({ c, s }: { c: CfContext; s: Status }) {
  const [left, setLeft] = useState<Out<"cloudflare.remove"> | null>(null);
  const remove = useOpMutation<Out<"cloudflare.remove">>("cloudflare.remove", {
    onSuccess: (r) => {
      setLeft(r.failed?.length ? r : null);
      if (!r.failed?.length)
        toast.success(
          (r.removed?.length ?? 0) === 1
            ? t("cf.removed_1")
            : t("cf.removed_n", { n: formatNumber(r.removed?.length ?? 0) }),
        );
    },
    onError: (e) => toast.error(e),
  });
  const envName = (id: string | undefined) => {
    for (const p of c.org.projects)
      for (const e of p.environments) if (e.id === id) return `${p.name} · ${e.name}`;
    return undefined;
  };
  const rows: CreatedRow[] = [
    ...(s.destinations ?? []).map((d) => ({
      key: d.id ?? "",
      type: "destination" as const,
      name: d.name ?? "",
      env: envName(d.env_id),
      state: <DeliveryBadge delivery={d.delivery} />,
    })),
    ...(s.logpush_jobs ?? []).map((j) => ({
      key: j.id ?? "",
      type: "logpush_job" as const,
      name: [datasetLabel(j.dataset ?? ""), j.scope_name || j.scope_id].filter(Boolean).join(" · "),
      env: envName(j.env_id),
      state: <DeliveryBadge delivery={j.delivery} />,
    })),
    ...(s.workers ?? []).map((w) => ({
      key: `${w.account_id}/${w.script}`,
      type: "worker" as const,
      name: w.script ?? "",
      state: <WorkerState state={w.state} />,
    })),
  ];
  if (rows.length === 0 && !left) return null;
  return (
    <Section
      title={t("cf.created")}
      variant="bare"
      actions={
        c.admin &&
        rows.length > 0 && (
          <ConfirmButton
            label={t("cf.remove_from")}
            title={t("cf.remove_title")}
            description={t("cf.remove_body", { n: formatNumber(rows.length) })}
            pending={remove.isPending}
            onConfirm={() => remove.mutate({ ...c.scope, id: c.install?.id })}
          />
        )
      }
    >
      <div className="flex flex-col gap-4">
        {left && (
          <Alert variant="error">
            <AlertTitle>
              {t("cf.remove_failed", { n: formatNumber(left.failed?.length ?? 0) })}
            </AlertTitle>
            <AlertDescription>
              <ul className="flex flex-col gap-1 text-foreground">
                {left.failed?.map((f) => (
                  <li key={`${f.type}/${f.name}`} className="[overflow-wrap:anywhere]">
                    {t(`cf.type_${f.type ?? "destination"}`)} <b>{f.name}</b>: {f.error}
                  </li>
                ))}
              </ul>
            </AlertDescription>
          </Alert>
        )}
        <DataGrid
          id="cloudflare-created"
          label={t("cf.created")}
          controls={false}
          columns={[
            {
              id: "name",
              header: t("cf.name"),
              className: "min-w-48",
              title: (r) => r.name,
              cell: (r) => <Middle>{r.name}</Middle>,
            },
            { id: "type", header: t("cf.what"), cell: (r) => t(`cf.type_${r.type}`) },
            {
              id: "env",
              header: t("cf.env"),
              className: "max-lg:hidden",
              title: (r) => r.env,
              cell: (r) => r.env ?? "—",
            },
            { id: "state", header: t("cf.status"), cell: (r) => r.state },
          ]}
          rows={rows}
          rowKey={(r) => r.key}
        />
      </div>
    </Section>
  );
}

const WORKER_TONE = { exporting: "success", removed: "warning", off: "neutral", gone: "neutral" };
export function WorkerState({ state }: { state: keyof typeof WORKER_TONE | undefined }) {
  if (!state) return <StatusBadge status={null} />;
  return (
    <StatusBadge
      tone={WORKER_TONE[state] as "success" | "warning" | "neutral"}
      label={t(`cf.state_${state}`)}
    />
  );
}
