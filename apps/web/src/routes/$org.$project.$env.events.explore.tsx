// `/events/explore` (08 §2.5): stored events newest first (events.list, server-side paging): time window, event
// names, insight filters (event, user and cohort scope), bots, and the columns shown (context fields and property
// keys, remembered per browser in `ket:grid:events-explore`).
import { createFileRoute } from "@tanstack/react-router";
import { useDeferredValue, useMemo, useState } from "react";
import { CONTEXT_COLUMNS, type ContextColumn, EventTable } from "@/components/data/event-table";
import { Choice, LoadMore, PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { NoAccess, QueryError } from "@/components/states";
import { Card, CardPanel } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { type Cohort, type EventRow, type Rule, useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/events/explore")({ component: Explorer });

const WINDOWS = {
  "1h": 3_600_000,
  "24h": 86_400_000,
  "7d": 7 * 86_400_000,
  "30d": 30 * 86_400_000,
  "90d": 90 * 86_400_000,
};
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
  const [span, setSpan] = useState<keyof typeof WINDOWS>("24h");
  const [names, setNames] = useState("");
  const [rules, setRules] = useState<Rule[]>([]);
  const [bots, setBots] = useState(false);
  const [grid, setGrid] = useState<Grid>(loadGrid);
  // the window's start is fixed until it changes, so paging stays on one snapshot
  const since = useMemo(() => new Date(Date.now() - WINDOWS[span]).toISOString(), [span]);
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

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("explore.title")} description={t("explore.body")} />
      <Card>
        <CardPanel className="flex flex-col gap-4">
          <div className="flex flex-wrap items-end gap-4">
            <Choice
              label={t("explore.window")}
              value={span}
              onChange={(v) => setSpan(v as keyof typeof WINDOWS)}
              options={Object.keys(WINDOWS).map((w) => ({
                value: w,
                label: t(`explore.window_${w}` as MessageKey),
              }))}
            />
            <Field className="w-72">
              <FieldLabel>{t("user.event_names")}</FieldLabel>
              <Input
                value={names}
                onChange={(e) => setNames(e.target.value)}
                placeholder="$pageview, signup"
              />
            </Field>
            <Label className="flex cursor-pointer items-center font-normal gap-2 pb-2 text-sm">
              <Checkbox
                checked={bots}
                onCheckedChange={(v) => setBots(!!v)}
                aria-label={t("events.include_bots")}
              />
              {t("events.include_bots")}
            </Label>
          </div>
          <RulesEditor
            label={t("explore.filters")}
            rules={rules}
            onChange={setRules}
            scopes={["event", "user", "cohort"]}
            cohorts={(cohorts.data?.cohorts ?? []).map((c) => ({ value: c.id, label: c.name }))}
          />
          <fieldset className="flex flex-col gap-2">
            <legend className="font-medium text-sm">{t("explore.columns")}</legend>
            <div className="flex flex-wrap gap-3">
              {CONTEXT_COLUMNS.map((c) => (
                <Label
                  key={c}
                  className="flex cursor-pointer items-center font-normal gap-1.5 text-sm"
                >
                  <Checkbox
                    checked={grid.columns.includes(c)}
                    onCheckedChange={(on) =>
                      update({
                        ...grid,
                        columns: on ? [...grid.columns, c] : grid.columns.filter((x) => x !== c),
                      })
                    }
                    aria-label={t(`events.col_${c}` as MessageKey)}
                  />
                  {t(`events.col_${c}` as MessageKey)}
                </Label>
              ))}
            </div>
            <Field className="max-w-md">
              <FieldLabel>{t("explore.prop_columns")}</FieldLabel>
              <Input
                value={grid.props}
                onChange={(e) => update({ ...grid, props: e.target.value })}
                placeholder="plan, $current_url"
              />
            </Field>
          </fieldset>
        </CardPanel>
      </Card>
      {q.isPending ? (
        <Skeleton className="h-64 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("explore.empty")}</p>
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
    </div>
  );
}
