// /nodes (26 §26, #557): the env's KRM monitors (or every env of the org with `?all=1`) with state, labels, OS,
// version, last seen and live CPU / memory / disk sparklines from `live_metrics.stream`; filters by state, OS,
// profile, label and text; "Add node" opens the wizard. Profiles are the page's second tab.
import { useNavigate } from "@tanstack/react-router";
import { ArrowUpCircle, Plus, Search, Server, X } from "lucide-react";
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
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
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

  const input: Record<string, unknown> = { org_id: org.id, limit: 100 };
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
  const live = useLiveMetrics(env.id, LIST_SUBS, 15, 900, read && can(project, "analytics:read"));
  // a state change on the stream refreshes the list (dots and last seen)
  // biome-ignore lint/correctness/useExhaustiveDependencies: the sequence number is the trigger
  useEffect(() => {
    if (live.statusSeq > 0) void pages.refetch();
  }, [live.statusSeq]);
  const spark = useMemo(
    () => ({
      cpu: byMonitor(live.series.cpu, true),
      mem: byMonitor(live.series.mem),
      disk: byMonitor(live.series.disk),
    }),
    [live.series],
  );

  if (!read) return <NoAccess />;

  const envs = new Map(
    org.projects.flatMap((p) => p.environments.map((e) => [e.id, { p, e }] as const)),
  );
  const hrefOf = (m: Monitor) => {
    const at = envs.get(m.env_id ?? "");
    return at ? `/${org.slug}/${at.p.slug}/${at.e.slug}/nodes/${m.id}` : `${base}/nodes/${m.id}`;
  };
  const rows = pages.data?.pages.flatMap((p) => p.monitors ?? []);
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
  const sparkCol = (id: "cpu" | "mem" | "disk", header: string): Column<Monitor> => ({
    id,
    header,
    className: "w-28",
    cell: (m) => {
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
  const columns: Column<Monitor>[] = [
    {
      id: "name",
      header: t("nodes.name"),
      title: (m) => m.hostname ?? m.name ?? undefined,
      cell: (m) => <Truncate>{m.name}</Truncate>,
    },
    {
      id: "state",
      header: t("nodes.state"),
      className: "w-28",
      cell: (m) => <NodeState state={m.state} reason={m.state_reason} />,
    },
    ...(all
      ? [
          {
            id: "env",
            header: t("nodes.environment"),
            className: "w-32",
            cell: (m: Monitor) => {
              const at = envs.get(m.env_id ?? "");
              return <Truncate>{at ? `${at.p.name} · ${at.e.name}` : "—"}</Truncate>;
            },
          },
        ]
      : []),
    // the live columns right after the state: the rest scrolls on narrow screens
    sparkCol("cpu", t("nodes.cpu")),
    sparkCol("mem", t("nodes.memory")),
    sparkCol("disk", t("nodes.disk")),
    {
      id: "labels",
      header: t("nodes.labels"),
      // below 2xl the live columns and Last seen keep their room (the label filter still works)
      className: "hidden 2xl:table-cell",
      title: (m) =>
        Object.entries(m.labels ?? {})
          .map(([k, v]) => `${k}=${v}`)
          .join(", ") || undefined,
      cell: (m) => <Labels labels={m.labels ?? {}} />,
    },
    {
      id: "os",
      header: t("nodes.os"),
      className: "hidden w-24 xl:table-cell",
      // the arch on hover: the column stays narrow beside the live columns
      title: (m) => osText(m) || undefined,
      cell: (m) => <Truncate>{m.os ? (OS_LABEL[m.os] ?? m.os) : "—"}</Truncate>,
    },
    {
      id: "version",
      header: t("nodes.version"),
      className: "hidden w-20 xl:table-cell",
      cell: (m) =>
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
      cell: (m) => <Ago at={m.last_seen_at} />,
    },
  ];
  const label = str(search.label);
  const filtered = ["state", "os", "label", "profile_id", "q"].some((k) => str(search[k]));
  const addLabel = () => {
    const v = labelDraft.trim();
    if (!v) return;
    set({ label: v });
    setLabelDraft("");
  };
  const counts = new Map<string, number>();
  for (const m of rows ?? []) counts.set(m.state ?? "", (counts.get(m.state ?? "") ?? 0) + 1);
  const add = write && (
    <Button onClick={() => setAdding(true)}>
      <Plus aria-hidden />
      {t("nodes.add")}
    </Button>
  );

  return (
    <Page>
      <PageHeader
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
          columns={columns}
          rows={rows}
          paging={pages}
          loading={pages.isPending}
          rowKey={(m) => m.id ?? ""}
          onOpen={(m) => void navigate({ href: hrefOf(m) })}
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
    <span className="flex min-w-0 items-center gap-1 overflow-hidden">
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
