// Flags list (08 §2.5 `/flags`): the project's flags with their state in every env (matrix), the kill switch for
// this env, URL-synced filter chips (type, state, lifecycle status), search and archived flags; remote config (json
// flags, 05 §9), the env's gradual rollouts (05 §5.1) and scheduled changes (05 §5.3), and the stale report (05 §7.2).

import { useInfiniteQuery, useQueries } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, type FilterDef, useUrlFilter } from "@/components/filter-bar";
import { Choice } from "@/components/flags/choice";
import { type RolloutPlan, RolloutProgress } from "@/components/flags/rollouts";
import { describePatch, type ScheduledChange } from "@/components/flags/scheduled";
import { useToggle } from "@/components/flags/use-flag";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, toneFromVariant } from "@/components/status-badge";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  defaultVariants,
  type EnvFlag,
  FLAG_KEY,
  parseIds,
  VALUE_TYPES,
  type ValueType,
} from "@/lib/flags";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

type View = "all" | "config" | "rollouts" | "scheduled" | "stale";
const VIEWS: View[] = ["all", "config", "rollouts", "scheduled", "stale"];

interface ListSearch {
  view?: View;
  type?: string;
  state?: string;
  status?: string;
}

export const Route = createFileRoute("/$org/$project/$env/flags/")({
  validateSearch: (s: Record<string, unknown>): ListSearch => {
    const out: ListSearch = {};
    if (VIEWS.includes(s.view as View) && s.view !== "all") out.view = s.view as View;
    for (const k of ["type", "state", "status"] as const)
      if (typeof s[k] === "string" && s[k] !== "") out[k] = s[k] as string;
    return out;
  },
  component: FlagsPage,
});

interface Stale {
  key: string;
  status: string;
  lifecycle: string;
  exposures_30d: number;
  dominant_variant: string | null;
  last_change_at: string;
  code_refs: number;
  safe_to_archive: boolean;
  no_data: boolean;
}

const STATUSES = ["new", "active", "launched", "inactive", "expired", "stale"] as const;
const statusVariant = (s: string) =>
  s === "stale" || s === "expired" ? "warning" : s === "launched" ? "success" : "secondary";
const statusTone = (s: string) => toneFromVariant(s === "archived" ? "warning" : statusVariant(s));

function FlagsPage() {
  const { project } = Route.useRouteContext();
  const { view = "all" } = Route.useSearch();
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);

  return (
    <Page>
      <PageHeader
        title={t("flags.title")}
        actions={
          can(project, "flags:write") && (
            <HideWhenEmpty>
              <Button onClick={() => setCreate(true)}>
                <Plus aria-hidden />
                {t("flags.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <div className="flex min-w-0 flex-col gap-4">
        <Tabs
          value={view}
          onValueChange={(v) =>
            void navigate({ to: ".", search: v === "all" ? {} : { view: v as View } })
          }
        >
          <TabsList aria-label={t("flags.views")} className="max-w-full overflow-x-auto">
            {VIEWS.map((v) => (
              <TabsTab key={v} value={v}>
                {t(`flags.view_${v}` as MessageKey)}
              </TabsTab>
            ))}
          </TabsList>
        </Tabs>
        {view === "stale" ? (
          <StaleReport />
        ) : view === "rollouts" ? (
          <EnvRollouts />
        ) : view === "scheduled" ? (
          <EnvScheduled />
        ) : (
          <FlagList configOnly={view === "config"} onCreate={() => setCreate(true)} />
        )}
      </div>
      <CreateDialog open={create} onOpenChange={setCreate} />
    </Page>
  );
}

function FlagList({ configOnly, onCreate }: { configOnly: boolean; onCreate: () => void }) {
  const { org, project, env } = Route.useRouteContext();
  const api = useApi();
  const navigate = useNavigate();
  const [search, setSearch] = useState("");
  const [archived, setArchived] = useState(false);
  const [type] = useUrlFilter("type");
  const [state] = useUrlFilter("state");
  const [lifecycle] = useUrlFilter("status");
  const toggle = useToggle(env.id);
  const canWrite = can(project, "flags:write");
  const input = { env_id: env.id, limit: 200, ...(archived ? { archived: true } : {}) };

  const list = useInfiniteQuery({
    queryKey: ["flags.list", input, "pages"],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ flags: EnvFlag[]; next: string | null }>(
        "flags.list",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  // shortcut: the other envs' column shows their first 200 flags; page them too once projects get that big
  const others = project.environments.filter((e) => e.id !== env.id);
  const matrix = useQueries({
    queries: others.map((e) =>
      opQuery<{ flags: EnvFlag[] }>(api, "flags.list", { env_id: e.id, limit: 200 }),
    ),
  });
  const stale = useOpQuery<{ flags: Stale[] }>("flags.stale_report", { project_id: project.id });
  const status = new Map((stale.data?.flags ?? []).map((s) => [s.key, s.status]));

  const needle = search.trim().toLowerCase();
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const statusOf = (f: EnvFlag) => (f.archived_at ? "archived" : status.get(f.key));
  const all = list.data?.pages.flatMap((p) => p.flags) ?? [];
  const flags = all.filter(
    (f) =>
      (!configOnly || f.value_type === "json") &&
      (!type || f.value_type === type) &&
      (!state || f.enabled === (state === "on")) &&
      // until the stale report is in, a status chip filters nothing (no false "no results")
      (!lifecycle || !stale.data || statusOf(f) === lifecycle) &&
      (needle === "" ||
        f.key.includes(needle) ||
        f.name?.toLowerCase().includes(needle) ||
        f.tags?.some((x) => x.toLowerCase().includes(needle))),
  );
  const filtered = needle !== "" || !!type || !!state || !!lifecycle;
  const onOff = (on: boolean) => (
    <StatusBadge tone={on ? "success" : "neutral"} label={on ? t("flags.on") : t("flags.off")} />
  );
  const filters: FilterDef[] = [
    ...(configOnly
      ? []
      : [
          {
            key: "type",
            label: t("flags.type"),
            options: VALUE_TYPES.map((v) => ({
              value: v,
              label: t(`flags.type_${v}` as MessageKey),
            })),
          },
        ]),
    {
      key: "state",
      label: t("flags.state_in", { env: env.name }),
      options: [
        { value: "on", label: t("flags.on") },
        { value: "off", label: t("flags.off") },
      ],
    },
    {
      key: "status",
      label: t("flags.status"),
      options: STATUSES.map((s) => ({ value: s, label: t(`flags.status_${s}` as MessageKey) })),
    },
  ];

  const columns: Column<EnvFlag>[] = [
    {
      id: "flag",
      header: t("flags.flag"),
      className: "min-w-44",
      title: (f) => f.name || f.key,
      cell: (f) => (
        <Link
          to={`${base}/${encodeURIComponent(f.key)}` as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium">{f.name || f.key}</span>
          <span className="truncate text-mono text-muted-foreground" title={f.key}>
            {f.key}
          </span>
        </Link>
      ),
    },
    {
      id: "type",
      header: t("flags.type"),
      cell: (f) => (
        <span className="text-muted-foreground">
          {t(`flags.type_${f.value_type}` as MessageKey)}
        </span>
      ),
    },
    // columns no row has a value for are left out
    ...(flags.some(statusOf)
      ? [
          {
            id: "status",
            header: t("flags.status"),
            cell: (f: EnvFlag) => {
              const st = statusOf(f);
              return st ? (
                <StatusBadge
                  tone={statusTone(st)}
                  label={t(
                    `flags.${st === "archived" ? "archived" : `status_${st}`}` as MessageKey,
                  )}
                />
              ) : null;
            },
          },
        ]
      : []),
    {
      id: "env",
      header: env.name,
      hideable: false,
      cell: (f) => {
        const pending = toggle.isPending && toggle.variables?.key === f.key;
        return (
          // the switch must not open the row
          // biome-ignore lint/a11y/noStaticElementInteractions: stops the row's click only
          <span onClick={(e) => e.stopPropagation()} onKeyDown={(e) => e.stopPropagation()}>
            <Switch
              aria-label={t("flags.toggle_in", { key: f.key, env: env.name })}
              checked={pending ? !!toggle.variables?.enabled : f.enabled}
              disabled={!canWrite || !!f.archived_at || pending}
              onCheckedChange={(enabled) => toggle.mutate({ env_id: env.id, key: f.key, enabled })}
            />
          </span>
        );
      },
    },
    ...others.map((e, i) => ({
      id: `env-${e.id}`,
      header: e.name,
      cell: (f: EnvFlag) => {
        const s = matrix[i].data?.flags.find((x) => x.key === f.key);
        return s ? onOff(s.enabled) : <span className="text-muted-foreground">—</span>;
      },
    })),
    ...(flags.some((f) => f.tags?.length)
      ? [
          {
            id: "tags",
            header: t("flags.tags"),
            title: (f: EnvFlag) => f.tags?.join(", "),
            cell: (f: EnvFlag) => (
              // two tags and a count keep rows one line high; the cell title lists them all
              <div className="flex items-center gap-1">
                {f.tags?.slice(0, 2).map((x) => (
                  <Badge key={x} variant="outline" className="max-w-28" title={x}>
                    <span className="truncate">{x}</span>
                  </Badge>
                ))}
                {(f.tags?.length ?? 0) > 2 && (
                  <span className="text-meta text-muted-foreground tabular-nums">
                    +{f.tags.length - 2}
                  </span>
                )}
              </div>
            ),
          },
        ]
      : []),
    {
      id: "updated",
      header: t("flags.updated"),
      defaultHidden: true,
      cell: (f) =>
        f.updated_at ? (
          <time dateTime={f.updated_at} title={formatDateTime(f.updated_at)}>
            {formatAgo(f.updated_at)}
          </time>
        ) : (
          "—"
        ),
    },
  ];

  return list.isError ? (
    <QueryError error={list.error} retry={() => list.refetch()} className="" />
  ) : (
    <DataGrid
      id="flags"
      label={configOnly ? t("flags.view_config") : t("flags.title")}
      columns={columns}
      rows={list.isPending ? undefined : flags}
      rowKey={(f) => f.key}
      loading={list.isPending}
      onOpen={(f) => void navigate({ href: `${base}/${encodeURIComponent(f.key)}` })}
      toolbar={
        <FilterBar filters={filters}>
          <Input
            type="search"
            size="sm"
            aria-label={t("flags.search")}
            placeholder={t("flags.search")}
            className="w-56 max-w-full"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
          />
          <Label className="flex items-center gap-2 font-normal text-meta text-muted-foreground">
            <Switch checked={archived} onCheckedChange={setArchived} />
            {t("flags.show_archived")}
          </Label>
        </FilterBar>
      }
      empty={
        <EmptyState
          firstRun
          variant={filtered ? "no-results" : "first-run"}
          title={
            configOnly
              ? t("flags.no_configs")
              : filtered
                ? t("flags.none_match_title")
                : t("flags.none")
          }
          action={
            !filtered && canWrite ? (
              <Button variant="outline" onClick={onCreate}>
                <Plus aria-hidden />
                {t("flags.new")}
              </Button>
            ) : undefined
          }
        />
      }
      footer={
        list.hasNextPage && (
          <Button
            variant="outline"
            size="sm"
            loading={list.isFetchingNextPage}
            onClick={() => list.fetchNextPage()}
          >
            {t("flags.load_more")}
          </Button>
        )
      }
    />
  );
}

function EnvRollouts() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const q = useOpQuery<{ plans: RolloutPlan[] }>("flags.list_rollout_plans", {
    env_id: env.id,
    limit: 100,
  });
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const tone = {
    active: "info",
    paused: "warning",
    halted: "error",
    completed: "success",
    cancelled: "neutral",
  } as const;
  const columns: Column<RolloutPlan>[] = [
    {
      id: "flag",
      header: t("flags.flag"),
      title: (p) => p.key,
      cell: (p) => (
        <Link
          to={`${base}/${encodeURIComponent(p.key)}` as "/"}
          className="truncate font-medium text-mono outline-none hover:underline focus-visible:underline"
        >
          {p.key}
        </Link>
      ),
    },
    {
      id: "rule",
      header: t("flags.rollout_rule"),
      cell: (p) => (
        <span className="text-mono text-muted-foreground">
          {p.rule_id === "$default" ? t("flags.default_rule") : p.rule_id}
        </span>
      ),
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: (p) => (
        <StatusBadge tone={tone[p.status]} label={t(`flags.plan_${p.status}` as MessageKey)} />
      ),
    },
    {
      id: "progress",
      header: t("flags.rollout_progress"),
      cell: (p) => <RolloutProgress plan={p} className="w-48" />,
    },
    {
      id: "next",
      header: t("flags.rollout_next"),
      cell: (p) =>
        p.status === "active" && p.next_at ? (
          <time dateTime={p.next_at} title={formatDateTime(p.next_at)}>
            {formatAgo(p.next_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "guards",
      header: t("flags.guards"),
      numeric: true,
      cell: (p) => p.guards.length,
    },
  ];
  return q.isError ? (
    <QueryError error={q.error} retry={() => q.refetch()} className="" />
  ) : (
    <DataGrid
      id="flag-rollouts"
      label={t("flags.view_rollouts")}
      columns={columns}
      rows={q.isPending ? undefined : q.data.plans}
      rowKey={(p) => p.id}
      loading={q.isPending}
      onOpen={(p) => void navigate({ href: `${base}/${encodeURIComponent(p.key)}` })}
      empty={
        <EmptyState
          title={t("flags.rollouts_none_env")}
          description={t("flags.rollouts_none_body")}
        />
      }
    />
  );
}

function EnvScheduled() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [status, setStatus] = useState<"pending" | "all">("pending");
  const q = useOpQuery<{ scheduled_changes: ScheduledChange[] }>("flags.list_scheduled_changes", {
    env_id: env.id,
    limit: 100,
    ...(status === "pending" ? { status: "pending" } : {}),
  });
  const cancel = useOpMutation("flags.cancel_scheduled_change", {
    onSuccess: () => toast.success(t("flags.sched_cancel_done")),
    onError: (e) => toast.error(e),
  });
  const canWrite = can(project, "flags:write");
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const columns: Column<ScheduledChange>[] = [
    {
      id: "when",
      header: t("flags.sched_when"),
      // the first column truncates to the free width by default; a date must stay whole
      className: "w-auto min-w-40 max-w-none whitespace-nowrap",
      cell: (c) => (
        <time dateTime={c.run_at} title={formatDateTime(c.run_at)} className="tabular-nums">
          {formatDateTime(c.run_at)}
        </time>
      ),
    },
    {
      id: "flag",
      header: t("flags.flag"),
      title: (c) => c.key,
      cell: (c) => (
        <Link
          to={`${base}/${encodeURIComponent(c.key)}` as "/"}
          className="truncate text-mono outline-none hover:underline focus-visible:underline"
        >
          {c.key}
        </Link>
      ),
    },
    {
      id: "what",
      header: t("flags.sched_what"),
      title: (c) => describePatch(c.patch),
      cell: (c) => describePatch(c.patch),
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: (c) => (
        <StatusBadge status={c.status} label={t(`flags.sched_${c.status}` as MessageKey)} />
      ),
    },
    {
      id: "comment",
      header: t("flags.comment"),
      className: "w-full",
      title: (c) => c.comment ?? c.error ?? undefined,
      cell: (c) => (
        <span
          className={
            c.error ? "truncate text-destructive-foreground" : "truncate text-muted-foreground"
          }
        >
          {c.error ?? c.comment ?? ""}
        </span>
      ),
    },
    ...(canWrite
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("flags.actions")}</span>,
            hideable: false,
            cell: (c: ScheduledChange) =>
              c.status === "pending" ? (
                <div className="flex justify-end">
                  <Button
                    size="xs"
                    variant="ghost"
                    aria-label={t("flags.sched_cancel_of", {
                      what: `${c.key}: ${describePatch(c.patch)}`,
                    })}
                    onClick={(e) => {
                      e.stopPropagation();
                      cancel.mutate({ env_id: env.id, id: c.id });
                    }}
                  >
                    {t("flags.sched_cancel")}
                  </Button>
                </div>
              ) : null,
          },
        ]
      : []),
  ];
  return q.isError ? (
    <QueryError error={q.error} retry={() => q.refetch()} className="" />
  ) : (
    <DataGrid
      id="flag-scheduled"
      label={t("flags.view_scheduled")}
      columns={columns}
      rows={q.isPending ? undefined : q.data.scheduled_changes}
      rowKey={(c) => c.id}
      loading={q.isPending}
      onOpen={(c) => void navigate({ href: `${base}/${encodeURIComponent(c.key)}` })}
      toolbar={
        <Tabs value={status} onValueChange={(v) => setStatus(v as "pending" | "all")}>
          <TabsList aria-label={t("flags.sched_filter")}>
            <TabsTab value="pending">{t("flags.sched_upcoming")}</TabsTab>
            <TabsTab value="all">{t("flags.sched_all")}</TabsTab>
          </TabsList>
        </Tabs>
      }
      empty={
        <EmptyState title={t("flags.sched_none_env")} description={t("flags.sched_none_body")} />
      }
    />
  );
}

function StaleReport() {
  const { org, project, env } = Route.useRouteContext();
  const [filter, setFilter] = useState<"all" | (typeof STATUSES)[number]>("stale");
  const [archive, setArchive] = useState<string | null>(null);
  const q = useOpQuery<{ flags: Stale[] }>("flags.stale_report", {
    project_id: project.id,
    ...(filter === "all" ? {} : { status: filter }),
  });
  const archiveOp = useOpMutation("flags.archive", {
    onSuccess: () => {
      toast.success(t("flags.archived_done"));
      setArchive(null);
    },
  });
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const canWrite = can(project, "flags:write");
  const columns: Column<Stale>[] = [
    {
      id: "flag",
      header: t("flags.flag"),
      title: (s) => s.key,
      cell: (s) => (
        <Link
          to={`${base}/${encodeURIComponent(s.key)}/usage` as "/"}
          className="truncate text-mono outline-none hover:underline focus-visible:underline"
        >
          {s.key}
        </Link>
      ),
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: (s) => (
        <span className="flex items-center gap-2">
          <StatusBadge
            tone={statusTone(s.status)}
            label={t(`flags.status_${s.status}` as MessageKey)}
          />
          {s.no_data && (
            <span className="text-meta text-muted-foreground">{t("flags.no_data")}</span>
          )}
        </span>
      ),
    },
    {
      id: "lifecycle",
      header: t("flags.lifecycle"),
      cell: (s) => (
        <span className="text-muted-foreground">{t(`flags.${s.lifecycle}` as MessageKey)}</span>
      ),
    },
    {
      id: "exposures",
      header: t("flags.exposures_30d"),
      numeric: true,
      cell: (s) => formatNumber(s.exposures_30d),
    },
    {
      id: "dominant",
      header: t("flags.dominant"),
      cell: (s) => <span className="text-mono">{s.dominant_variant ?? "—"}</span>,
    },
    {
      id: "last",
      header: t("flags.last_change"),
      cell: (s) => (
        <time dateTime={s.last_change_at} title={formatDateTime(s.last_change_at)}>
          {formatAgo(s.last_change_at)}
        </time>
      ),
    },
    { id: "refs", header: t("flags.code_refs"), numeric: true, cell: (s) => s.code_refs },
    {
      id: "actions",
      header: <span className="sr-only">{t("flags.actions")}</span>,
      hideable: false,
      cell: (s) => (
        <div className="flex items-center justify-end gap-2">
          {s.safe_to_archive && <StatusBadge tone="success" label={t("flags.safe_to_archive")} />}
          {canWrite && (
            <Button
              size="xs"
              variant="ghost"
              aria-label={t("flags.archive_key", { key: s.key })}
              onClick={() => setArchive(s.key)}
            >
              {t("flags.archive")}
            </Button>
          )}
        </div>
      ),
    },
  ];

  return (
    <>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="flag-stale"
          label={t("flags.view_stale")}
          columns={columns}
          rows={q.isPending ? undefined : q.data.flags}
          rowKey={(s) => s.key}
          loading={q.isPending}
          toolbar={
            <>
              <p className="min-w-0 flex-1 text-meta text-muted-foreground">
                {t("flags.stale_help")}
              </p>
              <Choice
                label={t("flags.status_filter")}
                className="w-44"
                value={filter}
                options={[
                  ["all", t("flags.status_all")],
                  ...STATUSES.map((s): [(typeof STATUSES)[number], string] => [
                    s,
                    t(`flags.status_${s}` as MessageKey),
                  ]),
                ]}
                onChange={setFilter}
              />
            </>
          }
          empty={
            <EmptyState title={t("flags.stale_none")} description={t("flags.stale_none_body")} />
          }
        />
      )}
      <AlertDialog open={archive !== null} onOpenChange={(o) => !o && setArchive(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.archive_title", { key: archive ?? "" })}</AlertDialogTitle>
            <AlertDialogDescription>{t("flags.archive_help")}</AlertDialogDescription>
          </AlertDialogHeader>
          {archiveOp.isError && (
            <p role="alert" className="px-6 text-destructive-foreground text-sm">
              {errorMessage(archiveOp.error)}
            </p>
          )}
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={archiveOp.isPending}
              onClick={() => archive && archiveOp.mutate({ project_id: project.id, key: archive })}
            >
              {t("flags.archive")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </>
  );
}

const slug = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9_.-]+/g, "-")
    .replace(/^[^a-z0-9]+/, "")
    .replace(/-+$/, "")
    .slice(0, 100);

function CreateDialog({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [keyEdited, setKeyEdited] = useState(false);
  const [type, setType] = useState<ValueType>("boolean");
  const [description, setDescription] = useState("");
  const [members, setMembers] = useState("small\nmedium\nlarge");
  const [permanent, setPermanent] = useState(false);
  const [clientVisible, setClientVisible] = useState(true);

  const create = useOpMutation<{ key: string }>("flags.create", {
    onSuccess: (f) => {
      onOpenChange(false);
      toast.success(t("flags.created", { key: f.key }));
      void navigate({
        href: `/${org.slug}/${project.slug}/${env.slug}/flags/${encodeURIComponent(f.key)}`,
      });
    },
  });
  const enumValues = parseIds(members);
  const effectiveKey = keyEdited ? key : slug(name);
  // A name that derives no valid key (e.g. "日本語") opens the Key field so the disabled Create has a visible cause.
  const keyInvalid = name.trim() !== "" && !FLAG_KEY.test(effectiveKey);
  const ok =
    name.trim() !== "" && FLAG_KEY.test(effectiveKey) && (type !== "enum" || enumValues.length > 0);

  function submit() {
    const variants = defaultVariants(type, enumValues);
    create.mutate({
      project_id: project.id,
      key: effectiveKey,
      name: name.trim(),
      value_type: type,
      ...(description ? { description } : {}),
      ...(variants ? { variants } : {}),
      ...(type === "enum" ? { enum_values: enumValues } : {}),
      lifecycle: permanent ? "permanent" : "temporary",
      client_visible: clientVisible,
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("flags.new")}</DialogTitle>
          <DialogDescription>{t("flags.new_body")}</DialogDescription>
        </DialogHeader>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok) submit();
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("flags.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} autoFocus />
              {!keyEdited && effectiveKey !== "" && (
                <FieldDescription className="font-mono">{effectiveKey}</FieldDescription>
              )}
            </Field>
            <Field>
              <FieldLabel>{t("flags.type")}</FieldLabel>
              <Choice
                label={t("flags.type")}
                value={type}
                options={VALUE_TYPES.map((v) => [v, t(`flags.type_${v}` as MessageKey)])}
                onChange={setType}
              />
              {/* the other types say it in their name */}
              {type === "json" && <FieldDescription>{t("flags.type_json_help")}</FieldDescription>}
            </Field>
            {type === "enum" && (
              <Field>
                <FieldLabel>{t("flags.enum_members")}</FieldLabel>
                <Textarea
                  className="font-mono"
                  rows={3}
                  value={members}
                  onChange={(e) => setMembers(e.target.value)}
                />
                <FieldDescription>{t("flags.enum_members_help")}</FieldDescription>
              </Field>
            )}
            <OptionalFields>
              <OptionalField label={t("flags.key")} set={keyInvalid}>
                <Field>
                  <FieldLabel>{t("flags.key")}</FieldLabel>
                  <Input
                    className="font-mono"
                    value={effectiveKey}
                    aria-invalid={keyInvalid || undefined}
                    onChange={(e) => {
                      setKeyEdited(true);
                      setKey(e.target.value);
                    }}
                  />
                  <FieldDescription>{t("flags.key_help")}</FieldDescription>
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.description")}>
                <Field>
                  <FieldLabel>{t("flags.description")}</FieldLabel>
                  <Textarea
                    rows={2}
                    value={description}
                    onChange={(e) => setDescription(e.target.value)}
                  />
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.permanent_flag")} onOpen={() => setPermanent(true)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={permanent} onCheckedChange={setPermanent} />
                  {t("flags.permanent_flag")}
                </Label>
              </OptionalField>
              <OptionalField label={t("flags.server_only")} onOpen={() => setClientVisible(false)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={clientVisible} onCheckedChange={setClientVisible} />
                  {t("flags.client_visible")}
                </Label>
              </OptionalField>
            </OptionalFields>
            {create.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(create.error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("flags.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
