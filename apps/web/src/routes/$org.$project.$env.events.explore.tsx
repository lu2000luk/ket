// `/events/explore` (08 §2.5): stored events newest first (events.list, server-side paging). The time range is the
// URL preset (`?range=`, top right); a toolbar holds event names, bots, the column menu (context fields) and
// property columns, remembered per browser in `ket:grid:events-explore`; insight filters (event, user and cohort
// scope) sit under it. A row opens the event drawer.
import { createFileRoute } from "@tanstack/react-router";
import { Columns3 } from "lucide-react";
import { useDeferredValue, useMemo, useState } from "react";
import { CONTEXT_COLUMNS, type ContextColumn, EventTable } from "@/components/data/event-table";
import { LoadMore } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { rangeBounds, TimeRangePicker, useRange } from "@/components/filter-bar";
import { Page, PageHeader } from "@/components/page";
import { Delayed, EmptyState, NoAccess, QueryError, TableSkeleton } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuPopup,
  MenuTrigger,
} from "@/components/ui/menu";
import { Switch } from "@/components/ui/switch";
import { useOpQuery } from "@/lib/api";
import { type Cohort, type EventRow, type Rule, useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/explore")({ component: Explorer });

const GRID_KEY = "ket:grid:events-explore";

interface Grid {
  columns: ContextColumn[];
  props: string;
}

function loadGrid(): Grid {
  try {
    const g = JSON.parse(localStorage.getItem(GRID_KEY) ?? "null");
    if (g && Array.isArray(g.columns)) return g;
  } catch {
    // storage blocked or garbage: defaults
  }
  return { columns: [], props: "" };
}

function saveGrid(g: Grid) {
  try {
    localStorage.setItem(GRID_KEY, JSON.stringify(g));
  } catch {
    // storage blocked: not remembered
  }
}

function Explorer() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const [range] = useRange("24h");
  const [names, setNames] = useState("");
  const [rules, setRules] = useState<Rule[]>([]);
  const [bots, setBots] = useState(false);
  const [grid, setGrid] = useState<Grid>(loadGrid);
  // the window's start is fixed until it changes, so paging stays on one snapshot
  const since = useMemo(() => rangeBounds(range).from, [range]);
  const events = useDeferredValue(
    names
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean)
      .join(","),
  );
  const filters = completeRules(rules);
  const cohorts = useOpQuery<{ cohorts: Cohort[] }>(
    "cohorts.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "cohorts:read") },
  );
  const q = useOpPages<{ events: EventRow[]; next?: string | null }>(
    "events.list",
    {
      env_id: env.id,
      since,
      limit: 100,
      ...(events ? { events: events.split(",") } : {}),
      ...(filters.length ? { filters } : {}),
      ...(bots ? { include_bots: true } : {}),
    },
    { staleTime: 0, enabled: can(project, "events:read") },
  );
  if (!can(project, "events:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.events) ?? [];
  const update = (g: Grid) => {
    setGrid(g);
    saveGrid(g);
  };
  const propCols = grid.props
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  const narrowed = !!events || filters.length > 0;

  return (
    <Page>
      <PageHeader
        title={t("explore.title")}
        description={t("explore.body")}
        actions={<TimeRangePicker fallback="24h" />}
      />
      <div className="flex flex-col gap-2">
        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <Input
            size="sm"
            aria-label={t("user.event_names")}
            placeholder={t("explore.names_placeholder")}
            className="max-w-xs"
            value={names}
            onChange={(e) => setNames(e.target.value)}
          />
          <Input
            size="sm"
            aria-label={t("explore.prop_columns")}
            placeholder={t("explore.prop_columns_placeholder")}
            className="max-w-xs font-mono"
            value={grid.props}
            onChange={(e) => update({ ...grid, props: e.target.value })}
          />
          <Label className="flex items-center gap-2 font-normal text-body">
            <Switch checked={bots} onCheckedChange={setBots} />
            {t("events.include_bots")}
          </Label>
          <div className="ms-auto">
            <Menu>
              <MenuTrigger render={<Button size="sm" variant="ghost" />}>
                <Columns3 aria-hidden />
                {t("explore.columns")}
                {grid.columns.length > 0 && (
                  <span className="rounded-sm bg-muted px-1 text-micro tabular-nums">
                    {grid.columns.length}
                  </span>
                )}
              </MenuTrigger>
              <MenuPopup align="end">
                <MenuGroup>
                  <MenuGroupLabel>{t("explore.columns")}</MenuGroupLabel>
                  {CONTEXT_COLUMNS.map((c) => (
                    <MenuCheckboxItem
                      key={c}
                      checked={grid.columns.includes(c)}
                      onCheckedChange={(on) =>
                        update({
                          ...grid,
                          columns: on ? [...grid.columns, c] : grid.columns.filter((x) => x !== c),
                        })
                      }
                    >
                      {t(`events.col_${c}` as MessageKey)}
                    </MenuCheckboxItem>
                  ))}
                </MenuGroup>
              </MenuPopup>
            </Menu>
          </div>
        </div>
        <RulesEditor
          label={t("explore.filters")}
          rules={rules}
          onChange={setRules}
          scopes={["event", "user", "cohort"]}
          cohorts={(cohorts.data?.cohorts ?? []).map((c) => ({ value: c.id, label: c.name }))}
        />
      </div>
      {q.isPending ? (
        <Delayed>
          <TableSkeleton rows={10} cols={4} />
        </Delayed>
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : rows.length === 0 ? (
        <EmptyState
          variant={narrowed ? "no-results" : "first-run"}
          title={t("explore.empty")}
          description={narrowed ? t("explore.empty_filtered") : t("explore.empty_body")}
        />
      ) : (
        <EventTable
          rows={rows}
          label={t("explore.title")}
          base={base}
          columns={grid.columns}
          props={propCols}
          virtual
        />
      )}
      <LoadMore q={q} />
    </Page>
  );
}
