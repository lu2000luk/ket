// Ket shares (21 §8.1-§8.2, §16): the list of what other Ket instances get, and one share with its peer, scope, the
// calls it takes (per hour and per Op) and its key: rotate (with or without a grace) and revoke. A key shows once.
import { Link, useNavigate } from "@tanstack/react-router";
import { Ban, KeyRound, Network, Pencil, Plus, RotateCcw } from "lucide-react";
import { type ReactNode, useState } from "react";
import { TimeSeries } from "@/components/charts/time-series";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, type PageTab } from "@/components/page";
import {
  Ago,
  Facts,
  Loaded,
  Section,
  SettingsPage,
  ShownOnce,
  when,
} from "@/components/settings/kit";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, formatUnit, t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";
import { ShareSheet } from "./share-editor";
import { type KetShare, kindName, scopeNames } from "./types";

export const sharingBase = (org: MeOrg) => `/${org.slug}/settings/ket-shares`;

export const sharingTabs = (org: MeOrg, pending?: number): PageTab[] => [
  { label: t("ks.shares"), href: sharingBase(org), exact: true },
  ...(can(org, "shares:admin")
    ? [
        {
          label: t("ks.requests"),
          href: `${sharingBase(org)}/requests`,
          count: pending || undefined,
        },
      ]
    : []),
];

/** The pairing requests that wait, for the tab's count. */
export function usePending(org: MeOrg) {
  const q = useOpQuery<{ requests: unknown[] }>(
    "peering_requests.list",
    { org_id: org.id, status: "pending", limit: 100 },
    { enabled: can(org, "shares:admin"), refetchInterval: 15_000 },
  );
  return q.data?.requests.length;
}

function useShareActions(org: MeOrg, onKey: (k: { share: KetShare; key: string }) => void) {
  const [rotating, setRotating] = useState<KetShare | null>(null);
  const [now, setNow] = useState(false);
  const rotate = useOpMutation<{ share: KetShare; key: string }>("ket_shares.rotate_key", {
    onSuccess: (r) => {
      setRotating(null);
      onKey(r);
    },
  });
  const revoke = useOpMutation<KetShare>("ket_shares.revoke", {
    onSuccess: () => toast.success(t("ks.revoked")),
    onError: (e) => toast.error(e),
  });
  const actions = (s: KetShare): ActionList =>
    can(org, "shares:admin") && s.status !== "revoked"
      ? [
          {
            id: "rotate",
            label: t("ks.rotate"),
            icon: <RotateCcw aria-hidden />,
            confirm: "dialog",
            onSelect: () => {
              rotate.reset();
              setNow(false);
              setRotating(s);
            },
          } as ActionList[number],
          {
            id: "revoke",
            label: t("ks.revoke"),
            icon: <Ban aria-hidden />,
            destructive: true,
            confirm: {
              title: t("ks.revoke_title", { name: s.name }),
              description: t("ks.revoke_body"),
              typed: s.name,
            },
            onSelect: () => revoke.mutateAsync({ org_id: org.id, share_id: s.id }),
          },
        ]
      : [];
  const dialog = (
    <ConfirmDialog
      open={rotating !== null}
      onOpenChange={(o) => !o && setRotating(null)}
      title={t("ks.rotate_title", { name: rotating?.name ?? "" })}
      description={now ? t("ks.rotate_now_body") : t("ks.rotate_body")}
      confirmLabel={t("ks.rotate")}
      destructive={now}
      keepOpen
      pending={rotate.isPending}
      error={rotate.error}
      extra={
        // biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label
        <label className="flex items-center justify-between gap-3 text-body">
          {t("ks.rotate_now")}
          <Switch checked={now} onCheckedChange={setNow} />
        </label>
      }
      onConfirm={() =>
        rotating &&
        rotate.mutate({
          org_id: org.id,
          share_id: rotating.id,
          ...(now ? { grace_s: 0 } : {}),
        })
      }
    />
  );
  return { actions, dialog };
}

/** The key of a share just made or rotated, and where it goes. */
function NewKey({ share, secret }: { share: KetShare; secret: string }) {
  return (
    <div className="flex flex-col gap-2">
      <ShownOnce label={t("ks.key_once", { name: share.name })} secret={secret} />
      <p className="text-meta text-muted-foreground">{t("ks.key_where")}</p>
    </div>
  );
}

export function SharesPage({ org }: { org: MeOrg }) {
  const navigate = useNavigate();
  const admin = can(org, "shares:admin");
  const [revoked, setRevoked] = useState(false);
  const [editing, setEditing] = useState<KetShare | "new" | null>(null);
  const [fresh, setFresh] = useState<{ share: KetShare; key: string } | null>(null);
  const q = useOpPages<{ shares: KetShare[]; next: string | null }>("ket_shares.list", {
    org_id: org.id,
    limit: 100,
    ...(revoked ? { revoked: true } : {}),
  });
  const { actions, dialog } = useShareActions(org, setFresh);
  const open = (s: KetShare) => `${sharingBase(org)}/${s.id}`;
  const add = (
    <Button onClick={() => setEditing("new")}>
      <Plus aria-hidden />
      {t("ks.new")}
    </Button>
  );
  const columns: Column<KetShare>[] = [
    {
      id: "name",
      header: t("ks.name"),
      className: "min-w-44",
      title: (s) => s.name,
      cell: (s) => (
        <Link
          to={open(s) as "/"}
          className="truncate rounded-sm font-medium outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
        >
          {s.name}
        </Link>
      ),
    },
    { id: "status", header: t("ks.status"), cell: (s) => <ShareStatus s={s} /> },
    {
      id: "peer",
      header: t("ks.peer"),
      className: "max-w-48",
      title: (s) => s.peer?.name ?? undefined,
      cell: (s) =>
        s.peer ? (
          <span className="truncate">{s.peer.name ?? s.peer.instance_id}</span>
        ) : (
          <span className="text-muted-foreground">{t("ks.no_peer")}</span>
        ),
    },
    {
      id: "data",
      header: t("ks.data"),
      className: "max-w-44 max-xl:hidden",
      title: (s) => s.data_kinds.map(kindName).join(", "),
      cell: (s) => (
        <span className="truncate text-muted-foreground">
          {s.data_kinds.map(kindName).join(", ") || "—"}
        </span>
      ),
    },
    {
      id: "mode",
      header: t("ks.mode"),
      className: "max-xl:hidden",
      cell: (s) => t(`ks.mode.${s.mode}`),
    },
    {
      id: "expires",
      header: t("ks.expires"),
      className: "max-lg:hidden",
      cell: (s) => (s.expires_at ? <Ago at={s.expires_at} /> : t("ks.never")),
    },
    { id: "used", header: t("ks.last_used"), cell: (s) => <Ago at={s.last_used_at} /> },
  ];
  const pending = usePending(org);
  return (
    <SettingsPage
      title={t("nav.ket_shares")}
      tabs={sharingTabs(org, pending)}
      actions={admin && <HideWhenEmpty>{add}</HideWhenEmpty>}
    >
      {fresh && <NewKey share={fresh.share} secret={fresh.key} />}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ket-shares"
          label={t("nav.ket_shares")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.shares)}
          loading={q.isPending}
          paging={q}
          rowKey={(s) => s.id}
          rowActionsLabel={(s) => t("ks.actions_named", { name: s.name })}
          rowActions={(s) => [
            admin &&
              s.status !== "revoked" && {
                id: "edit",
                label: t("ks.edit"),
                icon: <Pencil aria-hidden />,
                onSelect: () => setEditing(s),
              },
            ...actions(s),
          ]}
          onOpen={(s) => void navigate({ href: open(s) })}
          toolbar={
            <SegmentedControl size="sm" role="group" aria-label={t("ks.status")}>
              {[false, true].map((v) => (
                <SegmentedControlItem
                  key={String(v)}
                  aria-pressed={revoked === v}
                  data-pressed={revoked === v ? "" : undefined}
                  onClick={() => setRevoked(v)}
                >
                  {v ? t("ks.with_revoked") : t("ks.live")}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
          }
          empty={
            <EmptyState
              firstRun
              icon={<Network aria-hidden />}
              title={t("ks.none")}
              description={t("ks.none_body")}
              action={admin && add}
            />
          }
        />
      )}
      {dialog}
      <ShareSheet
        org={org}
        editing={editing}
        onClose={() => setEditing(null)}
        onCreated={(share, key) => {
          setEditing(null);
          setFresh({ share, key });
        }}
      />
    </SettingsPage>
  );
}

const ShareStatus = ({ s }: { s: KetShare }) => (
  <StatusBadge status={s.status} label={t(`ks.status.${s.status}`)} />
);

type Usage = {
  since: string;
  total: { calls: number; errors: number };
  series: { hour: string; calls: number; errors: number }[];
  ops: { op: string; calls: number; errors: number }[];
  truncated: boolean;
};

export function SharePage({ org, id }: { org: MeOrg; id: string }) {
  const admin = can(org, "shares:admin");
  const input = { org_id: org.id, share_id: id };
  const q = useOpQuery<{ share: KetShare; allowed_ops: string[] }>("ket_shares.get", input);
  const [editing, setEditing] = useState(false);
  const [fresh, setFresh] = useState<{ share: KetShare; key: string } | null>(null);
  const { actions, dialog } = useShareActions(org, setFresh);
  const forget = useOpMutation<KetShare>("ket_shares.update", {
    onSuccess: () => toast.success(t("settings.saved")),
    onError: (e) => toast.error(e),
  });
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const { share: s, allowed_ops } = q.data;
  const facts: [ReactNode, ReactNode, boolean?][] = [
    [t("ks.projects"), scopeNames(org, "projects", s.projects)],
    [t("ks.envs"), scopeNames(org, "envs", s.envs)],
    [
      t("ks.data"),
      <Chips key="d" items={s.data_kinds.map((k) => ({ key: k, label: kindName(k) }))} />,
    ],
    ...Object.entries(s.row_filters).map(
      ([k, f]) =>
        [t("ks.filter_label", { kind: kindName(k) }), f, true] as [string, string, boolean],
    ),
    [t("ks.mode"), t(`ks.mode.${s.mode}`)],
    [t("ks.pii"), t(`ks.pii.${s.pii}`)],
    [t("ks.sql"), s.sql ? t("common.on") : t("common.off")],
    ...(Object.keys(s.push).length > 0
      ? [
          [
            t("ks.push"),
            Object.entries(s.push)
              .map(([k, p]) => `${kindName(k)} → ${scopeNames(org, "envs", [p.env_id])}`)
              .join(", "),
          ] as [string, string],
        ]
      : []),
    ...(s.ip_allow.length ? [[t("ks.ips"), s.ip_allow.join(", ")] as [string, string]] : []),
    [t("ks.expires"), s.expires_at ? when(s.expires_at) : t("ks.never")],
  ];
  return (
    <SettingsPage
      title={s.name}
      breadcrumb={[{ label: t("nav.ket_shares"), href: sharingBase(org) }, { label: s.name }]}
      meta={
        <>
          <ShareStatus s={s} />
          {s.key && (
            <span className="font-mono text-mono">
              {s.key.display_prefix}…{s.key.rotating && ` · ${t("ks.rotating")}`}
            </span>
          )}
        </>
      }
      actions={
        admin &&
        s.status !== "revoked" && (
          <>
            <Button variant="outline" onClick={() => setEditing(true)}>
              <Pencil aria-hidden />
              {t("ks.edit")}
            </Button>
            <ActionMenu
              actions={[
                ...actions(s),
                s.peer && {
                  id: "forget",
                  label: t("ks.forget"),
                  icon: <KeyRound aria-hidden />,
                  confirm: { title: t("ks.forget"), description: t("ks.forget_body") },
                  onSelect: () => forget.mutateAsync({ ...input, reset_peer: true }),
                },
              ]}
            />
          </>
        )
      }
    >
      {fresh && <NewKey share={fresh.share} secret={fresh.key} />}
      <Section title={t("ks.gives")}>
        <Facts items={facts} />
      </Section>
      <Section title={t("ks.peer")}>
        {s.peer ? (
          <Facts
            items={[
              [t("ks.peer_name"), s.peer.name ?? "—"],
              [t("ks.instance"), s.peer.instance_id, true],
              [t("ks.version"), s.peer.ket_version ?? "—"],
              [t("ks.pinned"), <Ago key="p" at={s.peer.pinned_at} />],
              [t("ks.last_hello"), <Ago key="h" at={s.peer.last_hello_at} />],
              [t("ks.last_used"), <Ago key="u" at={s.last_used_at} />],
            ]}
          />
        ) : (
          <p className="text-body text-muted-foreground">{t("ks.no_peer_body")}</p>
        )}
      </Section>
      <UsageSection input={input} />
      <Section title={t("ks.allowed_ops", { n: formatNumber(allowed_ops.length) })} wide>
        <Chips items={allowed_ops.map((o) => ({ key: o, label: o }))} mono />
      </Section>
      {dialog}
      <ShareSheet
        org={org}
        editing={editing ? s : null}
        onClose={() => setEditing(false)}
        onCreated={() => {}}
      />
    </SettingsPage>
  );
}

function Chips({ items, mono }: { items: { key: string; label: string }[]; mono?: boolean }) {
  if (items.length === 0) return <span className="text-muted-foreground">—</span>;
  return (
    <ul className="flex max-h-60 flex-wrap gap-1 overflow-y-auto">
      {items.map((i) => (
        <li key={i.key}>
          <Badge variant="outline" className={mono ? "font-mono" : undefined}>
            {i.label}
          </Badge>
        </li>
      ))}
    </ul>
  );
}

const HOUR = 3_600_000;

/** The calls per hour with the quiet hours filled in, as chart columns. Exported for tests. */
export function usageColumns(u: Usage, now = Date.now()) {
  const by = new Map(u.series.map((p) => [Math.floor(Date.parse(p.hour) / HOUR), p]));
  const from = Math.floor(Date.parse(u.since) / HOUR);
  const to = Math.max(from + 1, Math.floor(now / HOUR));
  const hours = Array.from({ length: to - from + 1 }, (_, i) => from + i);
  return {
    xs: hours.map((h) => h * 3600),
    ys: [hours.map((h) => by.get(h)?.calls ?? 0), hours.map((h) => by.get(h)?.errors ?? 0)],
    labels: [t("ks.calls"), t("ks.errors")],
  };
}

function UsageSection({ input }: { input: { org_id: string; share_id: string } }) {
  const [days, setDays] = useState(7);
  // rounded to the hour, so the query key holds still
  const [now] = useState(() => Math.floor(Date.now() / HOUR) * HOUR);
  const q = useOpQuery<Usage>(
    "ket_shares.usage",
    { ...input, since: new Date(now - days * 24 * HOUR).toISOString() },
    { placeholderData: (p) => p },
  );
  return (
    <Section
      title={t("ks.usage")}
      wide
      actions={
        <SegmentedControl size="sm" role="group" aria-label={t("ks.period")}>
          {[1, 7, 30].map((n) => (
            <SegmentedControlItem
              key={n}
              aria-pressed={days === n}
              data-pressed={days === n ? "" : undefined}
              onClick={() => setDays(n)}
            >
              {formatUnit(n, "day")}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
      }
    >
      <Loaded q={q}>
        {(u) => (
          <div className="flex min-w-0 flex-col gap-4">
            <p className="text-body tabular-nums">
              {t("ks.usage_total", {
                calls: formatNumber(u.total.calls),
                errors: formatNumber(u.total.errors),
              })}
              {u.truncated && ` ${t("ks.usage_truncated")}`}
            </p>
            <TimeSeries label={t("ks.usage")} height={180} interval="hour" cols={usageColumns(u)} />
            {u.ops.length > 0 && (
              <table className="w-full text-body">
                <thead className="text-meta text-muted-foreground">
                  <tr>
                    <th className="py-1 text-start font-medium">{t("ks.op")}</th>
                    <th className="w-24 py-1 text-end font-medium">{t("ks.calls")}</th>
                    <th className="w-24 py-1 text-end font-medium">{t("ks.errors")}</th>
                  </tr>
                </thead>
                <tbody>
                  {u.ops.slice(0, 20).map((o) => (
                    <tr key={o.op} className="border-t">
                      <td className="max-w-0 truncate py-1.5 font-mono text-mono">{o.op}</td>
                      <td className="py-1.5 text-end tabular-nums">{formatNumber(o.calls)}</td>
                      <td className="py-1.5 text-end tabular-nums">{formatNumber(o.errors)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}
          </div>
        )}
      </Loaded>
    </Section>
  );
}
