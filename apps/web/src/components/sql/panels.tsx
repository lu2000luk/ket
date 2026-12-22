// The SQL editor's side panels: schema browser (sql.schema, sql.column_values), saved queries and views
// (insights.list kind sql) and the member's run history (sql.history).

import { keepPreviousData, useInfiniteQuery } from "@tanstack/react-query";
import { useEffect, useMemo, useState } from "react";
import { EntityIcon } from "@/components/icons/entity-icon";
import { QueryError } from "@/components/states";
import {
  Accordion,
  AccordionItem,
  AccordionPanel,
  AccordionTrigger,
} from "@/components/ui/accordion";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { Skeleton } from "@/components/ui/skeleton";
import { Spinner } from "@/components/ui/spinner";
import { useApi, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import {
  activeDialect,
  DIALECT_LABEL,
  type HistoryRun,
  type Insight,
  needsRewrite,
  type RawDialect,
  type SqlSchema,
} from "@/lib/sql";
import { cn } from "@/lib/utils";

const quote = (v: string) => `'${v.replace(/\\/g, "\\\\").replace(/'/g, "\\'")}'`;

function Loading() {
  return (
    <div
      className="flex flex-col gap-2 p-2"
      role="status"
      aria-busy="true"
      aria-label={t("state.loading")}
    >
      <Skeleton className="h-5 w-full" />
      <Skeleton className="h-5 w-3/4" />
      <Skeleton className="h-5 w-1/2" />
    </div>
  );
}

export function SchemaBrowser({
  schema,
  error,
  retry,
  envId,
  onInsert,
}: {
  schema?: SqlSchema;
  error?: unknown;
  retry(): void;
  envId: string;
  onInsert(text: string): void;
}) {
  const [filter, setFilter] = useState("");
  const f = filter.trim().toLowerCase();
  const views = useMemo(
    () =>
      (schema?.views ?? [])
        .map((v) => ({
          ...v,
          columns: v.columns.filter(
            (c) => !f || v.name.includes(f) || c.name.toLowerCase().includes(f),
          ),
        }))
        .filter((v) => !f || v.name.includes(f) || v.columns.length > 0),
    [schema, f],
  );
  if (error) return <QueryError error={error} retry={retry} />;
  if (!schema) return <Loading />;
  const props = schema.properties.filter((p) => !f || p.key.toLowerCase().includes(f));
  const cohorts = (schema.cohorts ?? []).filter((c) => !f || c.name.toLowerCase().includes(f));

  return (
    <div className="flex flex-col gap-2">
      <Input
        aria-label={t("sql.schema_filter")}
        placeholder={t("sql.schema_filter")}
        value={filter}
        onChange={(e) => setFilter(e.target.value)}
        size="sm"
      />
      <p className="px-1 text-meta text-muted-foreground">
        {t("sql.types_of", { dialect: DIALECT_LABEL[activeDialect(schema)] })}
      </p>
      <Accordion multiple aria-label={t("sql.schema")}>
        {views.map((v) => (
          <AccordionItem key={v.name} value={v.name}>
            <AccordionTrigger className="py-1.5 font-mono text-sm">{v.name}</AccordionTrigger>
            <AccordionPanel>
              <ul className="flex flex-col" aria-label={t("sql.columns_of", { view: v.name })}>
                <li>
                  <Button
                    variant="ghost"
                    size="xs"
                    className="font-mono"
                    onClick={() => onInsert(v.name)}
                  >
                    {t("sql.insert_view", { view: v.name })}
                  </Button>
                </li>
                {v.columns.map((c) => (
                  <li key={c.name} className="flex items-center gap-1">
                    <Button
                      variant="ghost"
                      size="xs"
                      className="min-w-0 flex-1 justify-start font-mono"
                      onClick={() => onInsert(c.name)}
                      aria-label={t("sql.insert_column", { column: c.name })}
                    >
                      <span className="truncate">{c.name}</span>
                      <span className="ms-auto truncate text-muted-foreground text-xs">
                        {c.type}
                      </span>
                    </Button>
                    <ValuesButton envId={envId} view={v.name} column={c.name} onInsert={onInsert} />
                  </li>
                ))}
              </ul>
            </AccordionPanel>
          </AccordionItem>
        ))}
        {props.length > 0 && (
          <AccordionItem value="$properties">
            <AccordionTrigger className="py-1.5 text-sm">{t("sql.properties")}</AccordionTrigger>
            <AccordionPanel>
              <ul className="flex flex-col" aria-label={t("sql.properties")}>
                {props.map((p) => {
                  const name = `${p.scope === "user" ? "user.properties" : "properties"}.${p.key}`;
                  return (
                    <li key={name} className="flex items-center gap-1">
                      <Button
                        variant="ghost"
                        size="xs"
                        className="min-w-0 flex-1 justify-start font-mono"
                        onClick={() => onInsert(name)}
                        aria-label={t("sql.insert_column", { column: name })}
                      >
                        <span className="truncate">{name}</span>
                        <span className="ms-auto text-muted-foreground text-xs">{p.type}</span>
                      </Button>
                      {p.scope === "event" && (
                        <ValuesButton
                          envId={envId}
                          view="events"
                          column="properties"
                          property={p.key}
                          onInsert={onInsert}
                        />
                      )}
                    </li>
                  );
                })}
              </ul>
            </AccordionPanel>
          </AccordionItem>
        )}
        {cohorts.length > 0 && (
          <AccordionItem value="$cohorts">
            <AccordionTrigger className="py-1.5 text-sm">{t("sql.cohorts")}</AccordionTrigger>
            <AccordionPanel>
              <ul className="flex flex-col" aria-label={t("sql.cohorts")}>
                {cohorts.map((c) => (
                  <li key={c.id}>
                    <Button
                      variant="ghost"
                      size="xs"
                      className="w-full justify-start"
                      onClick={() => onInsert(`inCohort('${c.id}')`)}
                    >
                      {c.name}
                    </Button>
                  </li>
                ))}
              </ul>
            </AccordionPanel>
          </AccordionItem>
        )}
      </Accordion>
    </div>
  );
}

function ValuesButton(props: {
  envId: string;
  view: string;
  column: string;
  property?: string;
  onInsert(text: string): void;
}) {
  const name = props.property ? `${props.column}.${props.property}` : props.column;
  return (
    <Popover>
      <PopoverTrigger
        render={
          <Button variant="ghost" size="xs" aria-label={t("sql.values_of", { column: name })} />
        }
      >
        {t("sql.values")}
      </PopoverTrigger>
      <PopoverPopup className="w-72" align="start">
        <PopoverTitle className="mb-2 font-mono text-sm">{name}</PopoverTitle>
        <ValuesList {...props} />
      </PopoverPopup>
    </Popover>
  );
}

function ValuesList({
  envId,
  view,
  column,
  property,
  onInsert,
}: {
  envId: string;
  view: string;
  column: string;
  property?: string;
  onInsert(text: string): void;
}) {
  const [prefix, setPrefix] = useState("");
  // one GROUP BY per pause in typing, not per key; the last list stays up meanwhile
  const [sent, setSent] = useState("");
  useEffect(() => {
    const id = setTimeout(() => setSent(prefix), 250);
    return () => clearTimeout(id);
  }, [prefix]);
  const q = useOpQuery<{ values: { value: string; count: number }[] }>(
    "sql.column_values",
    {
      env_id: envId,
      view,
      column,
      ...(property ? { property } : {}),
      ...(sent ? { prefix: sent } : {}),
    },
    { staleTime: 60_000, placeholderData: keepPreviousData },
  );
  return (
    <div className="flex flex-col gap-2">
      <Input
        size="sm"
        aria-label={t("sql.values_prefix")}
        placeholder={t("sql.values_prefix")}
        value={prefix}
        onChange={(e) => setPrefix(e.target.value)}
      />
      {q.isError ? (
        <p role="alert" className="text-destructive-foreground text-sm">
          {(q.error as Error).message}
        </p>
      ) : q.isPending ? (
        <Spinner aria-label={t("state.loading")} />
      ) : q.data.values.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("sql.no_values")}</p>
      ) : (
        <ul
          className="flex max-h-64 flex-col overflow-auto"
          aria-label={t("sql.values_of", { column })}
        >
          {q.data.values.map((v) => (
            <li key={v.value}>
              <Button
                variant="ghost"
                size="xs"
                className="w-full justify-start font-mono"
                onClick={() => onInsert(quote(v.value))}
              >
                <span className="truncate">{v.value === "" ? t("sql.empty_value") : v.value}</span>
                <span className="ms-auto text-muted-foreground tabular-nums">
                  {formatNumber(v.count)}
                </span>
              </Button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

export function SavedList({
  projectId,
  current,
  active,
  onOpen,
}: {
  projectId: string;
  current?: string;
  /** the active backend's raw dialect: raw queries of another one are flagged `needs_rewrite` */
  active: RawDialect;
  onOpen(i: Insight): void;
}) {
  const q = useOpQuery<{ insights: Insight[] }>("insights.list", {
    project_id: projectId,
    kind: "sql",
  });
  const [filter, setFilter] = useState("");
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Loading />;
  const f = filter.trim().toLowerCase();
  const list = q.data.insights.filter(
    (i) => !f || i.name.toLowerCase().includes(f) || i.view_name?.toLowerCase().includes(f),
  );
  return (
    <div className="flex flex-col gap-2">
      <Input
        size="sm"
        aria-label={t("sql.saved_filter")}
        placeholder={t("sql.saved_filter")}
        value={filter}
        onChange={(e) => setFilter(e.target.value)}
      />
      {list.length === 0 ? (
        <p className="p-2 text-muted-foreground text-sm">{t("sql.no_saved")}</p>
      ) : (
        <ul className="flex flex-col gap-0.5" aria-label={t("sql.saved")}>
          {list.map((i) => (
            <li key={i.id}>
              <Button
                variant="ghost"
                size="sm"
                className={cn(
                  "h-auto w-full flex-col items-start py-1.5",
                  i.id === current && "bg-accent",
                )}
                aria-current={i.id === current ? "true" : undefined}
                onClick={() => onOpen(i)}
              >
                <span className="flex w-full items-center gap-2">
                  <EntityIcon icon={i.icon} kind="insight" />
                  <span className="truncate">{i.name}</span>
                  {needsRewrite(i, active) && (
                    <Badge variant="warning" className="ms-auto shrink-0">
                      {t("sql.needs_rewrite_badge")}
                    </Badge>
                  )}
                  {i.view_name && (
                    <Badge
                      variant="outline"
                      className={cn("font-mono", !needsRewrite(i, active) && "ms-auto")}
                    >
                      {i.view_name}
                    </Badge>
                  )}
                </span>
                {i.description && (
                  <span className="w-full truncate text-start font-normal text-muted-foreground text-xs">
                    {i.description}
                  </span>
                )}
              </Button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

export function HistoryList({ envId, onOpen }: { envId: string; onOpen(run: HistoryRun): void }) {
  const api = useApi();
  const q = useInfiniteQuery({
    queryKey: ["sql.history", { env_id: envId }],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ runs: HistoryRun[]; next?: string | null }>(
        "sql.history",
        { env_id: envId, limit: 50, ...(pageParam ? { before: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: "",
    getNextPageParam: (p) => p.next || undefined,
    staleTime: 0,
  });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Loading />;
  const runs = q.data.pages.flatMap((p) => p.runs);
  if (runs.length === 0)
    return <p className="p-2 text-muted-foreground text-sm">{t("sql.no_history")}</p>;
  return (
    <div className="flex flex-col gap-2">
      <ul className="flex flex-col gap-0.5" aria-label={t("sql.history")}>
        {runs.map((r) => (
          <li key={r.id}>
            <Button
              variant="ghost"
              size="sm"
              className="h-auto w-full flex-col items-start py-1.5"
              onClick={() => onOpen(r)}
              aria-label={t("sql.open_run", {
                when: formatDateTime(r.ran_at),
                query: r.query.trim().split(/\r?\n/)[0].slice(0, 120),
              })}
            >
              <span className="line-clamp-2 w-full whitespace-pre-wrap break-all text-start font-mono text-xs">
                {r.query}
              </span>
              <span className="flex w-full gap-2 font-normal text-muted-foreground text-xs">
                <Badge variant={r.status === "ok" ? "outline" : "error"} size="sm">
                  {r.status === "ok" ? t("sql.status_ok") : (r.error_code ?? t("sql.status_error"))}
                </Badge>
                <span>{formatDateTime(r.ran_at)}</span>
                {r.rows != null && <span>{t("sql.n_rows", { n: formatNumber(r.rows) })}</span>}
                {r.duration_ms != null && <span>{r.duration_ms} ms</span>}
              </span>
            </Button>
          </li>
        ))}
      </ul>
      {q.hasNextPage && (
        <Button
          variant="outline"
          size="sm"
          onClick={() => q.fetchNextPage()}
          loading={q.isFetchingNextPage}
        >
          {t("sql.load_more")}
        </Button>
      )}
    </div>
  );
}
