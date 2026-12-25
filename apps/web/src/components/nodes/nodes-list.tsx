// /nodes (26 §26, #557): the env's KRM monitors (or every env of the org with `?all=1`) with state, labels, OS,
// version, last seen and live CPU / memory / disk sparklines from `live_metrics.stream`; filters by state, OS,
// profile, label and text; "Add node" opens the wizard. Profiles are the page's second tab. Railway services (27 §15,
// #572) list under a "Railway" group: the service's sum row (replica count, summed usage ÷ limit) and its replicas
// with region, Erlang node, roles, cluster state and Railway status; retired replicas show only when filtered for.
import { useNavigate } from "@tanstack/react-router";
import { ArrowUpCircle, Plus, Search, Server, TrainFront, X } from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import { fmtRatio } from "@/components/charts/format";
import { Sparkline } from "@/components/charts/sparkline";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { FilterBar, type FilterDef, ToggleChip, useUrlSearch } from "@/components/filter-bar";
import { AddNodeDialog } from "@/components/nodes/add-node";
import { NodeState } from "@/components/nodes/parts";
import { HideWhenEmpty, Page, PageHeader, type PageTab } from "@/components/page";
import { Ago, useScope } from "@/components/scripts/parts";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { useLiveMetrics } from "@/lib/live";
import {
  byMonitor,
  LIST_SUBS,
  lastValue,
  type Monitor,
  OS_LABEL,
  osText,
  type Profile,
  STATES,
} from "@/lib/nodes";
import {
  isRailway,
  LIST_SUBS_RAILWAY,
  type NodeRow,
  nodeRows,
  type Replica,
  ratioByMonitor,
  regionName,
  replicaOf,
  rolesText,
  rwDeployment,
  rwFirstSeen,
  rwNode,
  rwRegion,
  rwRoles,
  rwService,
  rwStatus,
  statusText,
} from "@/lib/railway-nodes";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export function nodeTabs(base: string): PageTab[] {
  return [
    { label: t("nodes.tab_nodes"), href: `${base}/nodes`, exact: true },
    { label: t("nodes.tab_profiles"), href: `${base}/nodes/profiles` },
  ];
}

const str = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export function NodesList() {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const { search, set } = useUrlSearch();
  const all = search.all === "1" || search.all === 1 || search.all === true;
  const [typed, setTyped] = useState(str(search.q) ?? "");
  const q = useDebounced(typed);
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if ((q || undefined) !== str(search.q)) set({ q: q || undefined });
  }, [q]);
  const [labelDraft, setLabelDraft] = useState("");
  const [adding, setAdding] = useState(false);
  const read = can(project, "monitors:read");
  const write = can(project, "monitors:write");

  const input: Record<string, unknown> = { org_id: org.id, limit: 100, hide_retired: true };
  if (!all) input.env_id = env.id;
  for (const k of ["state", "os", "label", "profile_id", "q"])
    if (str(search[k])) input[k] = search[k];
  const pages = useOpPages<{ monitors: Monitor[]; next: string | null }>(
    "krm_monitors.list",
    input,
    { enabled: read, refetchInterval: 30_000 },
  );
  const profiles = useOpQuery<{ profiles: Profile[] }>(
    "krm_profiles.list",
    { env_id: env.id, limit: 100 },
    { enabled: read },
  );
  const listed = useMemo(() => pages.data?.pages.flatMap((p) => p.monitors ?? []), [pages.data]);
  const railway = !!listed?.some(isRailway);
  const replicas = useOpQuery<{ items: Replica[] }>(
    "railway_replicas.list",
    { org_id: org.id, limit: 100 },
    { enabled: read && railway, refetchInterval: 30_000 },
  );
  const live = useLiveMetrics(
    env.id,
    railway ? LIST_SUBS_RAILWAY : LIST_SUBS,
    15,
    900,
    read && can(project, "analytics:read"),
  );
  // a state change on the stream refreshes the list (dots and last seen)
  // biome-ignore lint/correctness/useExhaustiveDependencies: the sequence number is the trigger
  useEffect(() => {
    if (live.statusSeq > 0) void pages.refetch();
  }, [live.statusSeq]);
  // Railway monitors have no utilization series: their usage ÷ their limit stands in
  const spark = useMemo(
    () => ({
      cpu: new Map([
        ...byMonitor(live.series.cpu, true),
        ...ratioByMonitor(live.series.rw_cpu, live.series.rw_cpu_limit),
      ]),
      mem: new Map([
        ...byMonitor(live.series.mem),
        ...ratioByMonitor(live.series.rw_mem, live.series.rw_mem_limit),
      ]),
      disk: byMonitor(live.series.disk),
    }),
    [live.series],
  );
  // the Railway services opened past their first replicas (comma-separated group keys in `?open=`)
  const openKeys = str(search.open);
  const opened = useMemo(() => new Set(openKeys?.split(",") ?? []), [openKeys]);
  const rows = useMemo(() => (listed ? nodeRows(listed, opened) : undefined), [listed, opened]);
  const openGroup = (key: string) => set({ open: [...opened, key].join(",") });
  // Railway reports no disk: the Disk column only when a machine is listed
  const machines = !rows || rows.some((r) => r.kind === "machine");

  if (!read) return <NoAccess />;

  const envs = new Map(
    org.projects.flatMap((p) => p.environments.map((e) => [e.id, { p, e }] as const)),
  );
  const hrefOf = (m: Monitor) => {
    const at = envs.get(m.env_id ?? "");
    return at ? `/${org.slug}/${at.p.slug}/${at.e.slug}/nodes/${m.id}` : `${base}/nodes/${m.id}`;
  };
  const filters: FilterDef[] = [
    {
      key: "state",
      label: t("nodes.state"),
      options: STATES.map((s) => ({ value: s, label: t(`nodes.state_${s}` as MessageKey) })),
    },
    {
      key: "os",
      label: t("nodes.os"),
      options: Object.entries(OS_LABEL).map(([value, label]) => ({ value, label })),
    },
    ...(all
      ? []
      : [
          {
            key: "profile_id",
            label: t("nodes.profile"),
            options: (profiles.data?.profiles ?? []).map((p) => ({
              value: p.id ?? "",
              label: p.name ?? "",
            })),
          },
        ]),
  ];
  const sparkCol = (id: "cpu" | "mem" | "disk", header: string): Column<NodeRow> => ({
    id,
    header,
    className: "w-28",
    cell: ({ m }) => {
      const vs = spark[id].get(m.id ?? "");
      const last = lastValue(vs);
      if (last == null) return <span className="text-muted-foreground">—</span>;
      return (
        <span className="flex items-center justify-end gap-2">
          <Sparkline values={vs ?? []} label={`${header} ${m.name}`} width={44} height={20} />
          <span className="w-9 text-end tabular-nums">{fmtRatio(last)}</span>
        </span>
      );
    },
  });
  const items = replicas.data?.items;
  const columns: Column<NodeRow>[] = [
    {
      id: "name",
      header: t("nodes.name"),
      title: (r) => nameTitle(r, items),
      cell: (r) => <NameCell row={r} onMore={openGroup} />,
    },
    {
      id: "state",
      header: t("nodes.state"),
      className: "w-28",
      cell: ({ m }) => <NodeState state={m.state} reason={m.state_reason} />,
    },
    ...(all
      ? [
          {
            id: "env",
            header: t("nodes.environment"),
            className: "w-32",
            cell: ({ m }: NodeRow) => {
              const at = envs.get(m.env_id ?? "");
              return <Truncate>{at ? `${at.p.name} · ${at.e.name}` : "—"}</Truncate>;
            },
          },
        ]
      : []),
    // the live columns right after the state: the rest scrolls on narrow screens
    sparkCol("cpu", t("nodes.cpu")),
    sparkCol("mem", t("nodes.memory")),
    ...(machines ? [sparkCol("disk", t("nodes.disk"))] : []),
    ...(railway ? railwayColumns(items) : []),
    {
      id: "labels",
      header: t("nodes.labels"),
      // below 2xl the live columns and Last seen keep their room (the label filter still works)
      className: "hidden 2xl:table-cell",
      title: ({ m }) =>
        Object.entries(m.labels ?? {})
          .map(([k, v]) => `${k}=${v}`)
          .join(", ") || undefined,
      cell: ({ m }) => <Labels labels={m.labels ?? {}} />,
    },
    {
      id: "os",
      header: t("nodes.os"),
      className: "hidden w-24 xl:table-cell",
      // the arch on hover: the column stays narrow beside the live columns
      title: ({ m }) => osText(m) || undefined,
      cell: ({ m }) => <Truncate>{m.os ? (OS_LABEL[m.os] ?? m.os) : "—"}</Truncate>,
    },
    {
      id: "version",
      header: t("nodes.version"),
      className: "hidden w-20 xl:table-cell",
      cell: ({ m }) =>
        m.agent_version ? (
          <span
            className="flex items-center gap-1.5"
            title={m.update_available ? t("nodes.update_available") : undefined}
          >
            <span className="tabular-nums">{m.agent_version}</span>
            {m.update_available && (
              <ArrowUpCircle
                aria-label={t("nodes.update_available")}
                className="size-3.5 shrink-0 text-warning-foreground"
              />
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "seen",
      header: t("nodes.last_seen"),
      className: "w-28",
      cell: ({ m }) => <Ago at={m.last_seen_at} />,
    },
  ];
  // a "Show n more" row is blank past its name cell
  const gridColumns = columns.map((c, i) =>
    i === 0
      ? c
      : {
          ...c,
          title: (r: NodeRow) => (r.kind === "more" ? undefined : c.title?.(r)),
          cell: (r: NodeRow) => (r.kind === "more" ? null : c.cell(r)),
        },
  );
  const label = str(search.label);
  const filtered = ["state", "os", "label", "profile_id", "q"].some((k) => str(search[k]));
  const addLabel = () => {
    const v = labelDraft.trim();
    if (!v) return;
    set({ label: v });
    setLabelDraft("");
  };
  const counts = new Map<string, number>();
  for (const { m } of rows ?? []) counts.set(m.state ?? "", (counts.get(m.state ?? "") ?? 0) + 1);
  const add = write && (
    <Button onClick={() => setAdding(true)}>
      <Plus aria-hidden />
      {t("nodes.add")}
    </Button>
  );

  return (
    <Page>
      <PageHeader
        loading={pages.isPending}
        title={t("nodes.title")}
        description={
          rows && rows.length > 0
            ? STATES.filter((s) => counts.get(s))
                .map((s) => `${counts.get(s)} ${t(`nodes.state_${s}` as MessageKey).toLowerCase()}`)
                .join(" · ")
            : undefined
        }
        actions={add && <HideWhenEmpty>{add}</HideWhenEmpty>}
        tabs={nodeTabs(base)}
      />
      {pages.isError ? (
        <QueryError error={pages.error} retry={() => pages.refetch()} />
      ) : (
        <DataGrid
          id="nodes"
          label={t("nodes.title")}
          columns={gridColumns}
          rows={rows}
          paging={pages}
          loading={pages.isPending}
          rowKey={({ m, kind }) => (kind === "more" ? `more:${m.group_key}` : (m.id ?? ""))}
          onOpen={({ m, kind }) =>
            kind === "more" ? openGroup(m.group_key ?? "") : void navigate({ href: hrefOf(m) })
          }
          group={
            railway ? (r) => t(`nodes.group_${r.group || "machines"}` as MessageKey) : undefined
          }
          toolbar={
            <FilterBar
              filters={filters}
              end={
                <Tabs
                  value={all ? "all" : "env"}
                  onValueChange={(v) => set({ all: v === "all" ? "1" : undefined })}
                >
                  <TabsList variant="segmented" aria-label={t("nodes.scope")}>
                    <TabsTab value="env">{env.name}</TabsTab>
                    <TabsTab value="all">{t("nodes.all_envs")}</TabsTab>
                  </TabsList>
                </Tabs>
              }
            >
              <div className="relative">
                <Search
                  aria-hidden
                  className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
                />
                <Input
                  size="sm"
                  value={typed}
                  onChange={(e) => setTyped(e.target.value)}
                  placeholder={t("nodes.search")}
                  aria-label={t("nodes.search")}
                  className="w-40 ps-6 lg:w-52"
                />
              </div>
              {label ? (
                <ToggleChip pressed onPressedChange={() => set({ label: undefined })}>
                  {t("nodes.label")}: <span className="font-mono">{label}</span>
                  <X aria-hidden className="size-3" />
                </ToggleChip>
              ) : (
                <Input
                  size="sm"
                  value={labelDraft}
                  onChange={(e) => setLabelDraft(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") {
                      e.preventDefault();
                      addLabel();
                    }
                  }}
                  placeholder="role=web"
                  aria-label={t("nodes.label_filter")}
                  className="w-32 font-mono"
                />
              )}
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("nodes.none_match")}
                action={
                  <Button
                    variant="outline"
                    onClick={() => {
                      setTyped("");
                      set({
                        state: undefined,
                        os: undefined,
                        label: undefined,
                        profile_id: undefined,
                        q: undefined,
                      });
                    }}
                  >
                    {t("nodes.clear_filters")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                firstRun
                icon={<Server aria-hidden />}
                title={t("nodes.empty")}
                action={add}
              />
            )
          }
        />
      )}
      <AddNodeDialog open={adding} onOpenChange={setAdding} />
    </Page>
  );
}

const MAX_CHIPS = 2;

/** A node's labels as borderless muted chips, the rest as "+n" (the full list on hover). */
export function Labels({ labels }: { labels: Record<string, string> }) {
  const entries = Object.entries(labels).sort(([a], [b]) => a.localeCompare(b));
  if (!entries.length) return <span className="text-muted-foreground">—</span>;
  return (
    // inline: a right-aligned facts value keeps its chips on the value edge
    <span className="inline-flex min-w-0 max-w-full items-center gap-1 overflow-hidden align-middle">
      {entries.slice(0, MAX_CHIPS).map(([k, v]) => (
        <span
          key={k}
          className="min-w-0 max-w-32 shrink truncate rounded-sm bg-muted px-1.5 font-mono text-mono text-muted-foreground leading-5"
        >
          {k}={v}
        </span>
      ))}
      {entries.length > MAX_CHIPS && (
        <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
          +{entries.length - MAX_CHIPS}
        </span>
      )}
    </span>
  );
}

const replicasText = (n: number) =>
  t(n === 1 ? "nodes.rw_replicas_one" : "nodes.rw_replicas", { n: formatNumber(n) });

/** The name's hover: a service with its replica count, a replica with its Erlang node (that column is wide-only). */
function nameTitle(r: NodeRow, items: Replica[] | undefined): string | undefined {
  const { m, kind } = r;
  if (kind === "more") return undefined;
  if (kind === "service") return `${rwService(m) ?? m.name} · ${replicasText(r.replicas ?? 0)}`;
  const node = kind === "replica" ? (replicaOf(m, items)?.node ?? rwNode(m)) : undefined;
  return [m.hostname ?? m.name, node].filter(Boolean).join(" · ") || undefined;
}

/**
 * The name cell: a Railway service's sum row names the service and counts its replicas (the count from 2xl up, else
 * on hover, so the name keeps the width); replicas are indented; a folded service ends in a "Show n more" button.
 */
function NameCell({ row, onMore }: { row: NodeRow; onMore: (groupKey: string) => void }) {
  const { m, kind } = row;
  if (kind === "service")
    return (
      <span className="flex min-w-0 items-center gap-1.5">
        <TrainFront aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
        <span className="min-w-0 truncate font-medium">{rwService(m) ?? m.name}</span>
        <span className="hidden shrink-0 text-meta text-muted-foreground tabular-nums 2xl:inline">
          {replicasText(row.replicas ?? 0)}
        </span>
      </span>
    );
  if (kind === "more")
    return (
      <span className="flex min-w-0 items-center ps-4">
        <Button size="xs" variant="ghost" onClick={() => onMore(m.group_key ?? "")}>
          {t("nodes.rw_show_more", { n: formatNumber(row.replicas ?? 0) })}
        </Button>
      </span>
    );
  if (kind === "replica")
    return (
      <span className="flex min-w-0 items-center ps-5">
        <Truncate>{m.name}</Truncate>
      </span>
    );
  return <Truncate>{m.name}</Truncate>;
}

const dash = <span className="text-muted-foreground">—</span>;

const CLUSTER_TONE: Record<string, Tone> = {
  clustered: "success",
  joining: "info",
  not_clustered: "warning",
};

/** The Railway columns: region, cluster state (Ket's replicas), Railway status, Erlang node and roles. */
function railwayColumns(items: Replica[] | undefined): Column<NodeRow>[] {
  const own = (r: NodeRow) => (r.kind === "replica" ? replicaOf(r.m, items) : undefined);
  return [
    {
      id: "rw_region",
      header: t("nodes.rw_region"),
      className: "w-28",
      title: ({ m, kind, regions }) =>
        kind === "service" ? regions?.map(regionName).join(", ") || undefined : rwRegion(m),
      cell: ({ m, kind, regions }) => {
        if (kind === "service" && regions && regions.length > 1)
          return (
            <span className="text-muted-foreground tabular-nums">
              {t("nodes.rw_regions", { n: formatNumber(regions.length) })}
            </span>
          );
        const region = kind === "service" ? regions?.[0] : kind === "replica" && rwRegion(m);
        return region ? (
          <span className="inline-flex max-w-full truncate rounded-sm bg-muted px-1.5 text-meta text-muted-foreground leading-5">
            {regionName(region)}
          </span>
        ) : (
          dash
        );
      },
    },
    {
      id: "rw_cluster",
      header: t("nodes.rw_cluster"),
      className: "w-32",
      title: (r) => own(r)?.error ?? undefined,
      cell: (r) => {
        const rep = own(r);
        if (!rep?.state) return dash;
        return (
          <StatusBadge
            plain
            status={rep.state}
            tone={CLUSTER_TONE[rep.state] ?? "neutral"}
            label={t(`nodes.rw_cluster_${rep.state}` as MessageKey)}
          />
        );
      },
    },
    {
      id: "rw_status",
      header: t("nodes.rw_status"),
      className: "w-28",
      title: ({ m }) => {
        const dep = rwDeployment(m);
        const seen = rwFirstSeen(m);
        return (
          [
            dep && t("nodes.rw_deployment", { id: dep.slice(0, 8) }),
            seen && t("nodes.rw_started", { ago: formatAgo(new Date(seen).toISOString()) }),
          ]
            .filter(Boolean)
            .join(" · ") || undefined
        );
      },
      cell: ({ m, kind }) => {
        const status = kind === "replica" && rwStatus(m);
        return status ? <Truncate>{statusText(status)}</Truncate> : dash;
      },
    },
    {
      id: "rw_node",
      header: t("nodes.rw_node"),
      // wide screens only (the name's hover has it): the live, version and last-seen columns keep their room
      className: "hidden w-40 2xl:table-cell",
      title: (r) => own(r)?.node ?? rwNode(r.m) ?? undefined,
      cell: (r) => {
        const node = own(r)?.node ?? (r.kind === "replica" ? rwNode(r.m) : undefined);
        return node ? <span className="block truncate font-mono text-mono">{node}</span> : dash;
      },
    },
    {
      id: "rw_roles",
      header: t("nodes.rw_roles"),
      className: "w-28",
      title: (r) => (own(r)?.roles ?? rwRoles(r.m)).join(", ") || undefined,
      cell: (r) => {
        const roles = r.kind === "replica" ? (own(r)?.roles ?? rwRoles(r.m)) : [];
        return roles.length ? <Truncate>{rolesText(roles)}</Truncate> : dash;
      },
    },
  ];
}
