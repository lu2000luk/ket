// A saved SQL insight (`kind: "sql"`, 02 §10.9) shown read-only: its query, declared params and the result of
// `insights.run` as a table. Editing it (KetQL editor, viz picker, transforms) is roadmap #155.

import { AgentChangeLine } from "@/components/agent/change-line";
import { DataTable } from "@/components/charts/chart-frame";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import type { MeEnv, MeProject } from "@/lib/session";

interface SqlResult {
  columns: { name?: string; type?: string }[];
  rows: unknown[][];
  meta?: { truncated?: boolean };
}

const cell = (v: unknown) =>
  v == null ? null : typeof v === "object" ? JSON.stringify(v) : String(v);

export function SqlInsight({
  insight,
  env,
}: {
  insight: SavedInsight;
  project: MeProject;
  env: MeEnv;
}) {
  const q = insight.query as { query?: string; dialect?: string; params?: Record<string, unknown> };
  const run = useOpQuery<SqlResult>(
    "insights.run",
    { env_id: env.id, id: insight.id },
    { staleTime: 0 },
  );
  return (
    <div className="flex flex-col gap-4 p-6">
      <header className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0">
          <h1 className="break-words text-title">{insight.name}</h1>
          {insight.description && (
            <p className="text-muted-foreground text-sm">{insight.description}</p>
          )}
        </div>
        <OpenInScratchpad kind="insight" id={insight.id} />
      </header>
      <AgentChangeLine type="insights" id={insight.id} />
      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2">
            {t("sql_insight.query")} <Badge variant="outline">{q.dialect ?? "ketql"}</Badge>
            {insight.view_name && (
              <Badge variant="secondary">
                {t("sql_insight.view", { name: insight.view_name })}
              </Badge>
            )}
          </CardTitle>
          <CardDescription>{t("sql_insight.readonly")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <pre className="overflow-auto rounded-md bg-muted p-3 font-mono text-xs">{q.query}</pre>
        </CardPanel>
      </Card>
      {run.isError ? (
        <QueryError error={run.error} retry={() => run.refetch()} />
      ) : run.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : (
        <DataTable
          caption={t("sql_insight.result")}
          columns={run.data.columns.map((c) => c.name ?? "")}
          rows={run.data.rows.map((r) => r.map(cell))}
          numeric={() => false}
        />
      )}
    </div>
  );
}
