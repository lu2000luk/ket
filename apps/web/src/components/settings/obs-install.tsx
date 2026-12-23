// What an observability kind adds to an install (21 §3.3, §4, §16): the matrix of signals and directions, the push
// guide (Ket and the vendor side by side), and the Pull and Federation tabs.
import { Check, KeyRound, Play } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { KexField, kexError } from "@/components/kex-field";
import { RULE_VARIABLES } from "@/components/otel/forward-rules";
import { SourceStatuses } from "@/components/otel/sources";
import { EmptyState, QueryError } from "@/components/states";
import { ToggleChips } from "@/components/toggle-chips";
import { Button } from "@/components/ui/button";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { type OpInput, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, formatUnit, type MessageKey, t } from "@/lib/i18n";
import type { ObsQueryResult } from "@/lib/otel";
import { toast } from "@/lib/toast";
import { type KindSchema, schemaFields, switchDefaults } from "./kind-schema";
import { CodeBlock, Loaded, Section, SettingsForm, ShownOnce } from "./kit";

export const SIGNALS = ["traces", "logs", "metrics"] as const;
const DIRECTIONS = ["push", "pull", "backfill", "federated", "export"] as const;
export type Direction = (typeof DIRECTIONS)[number];
export type Matrix = Partial<
  Record<Direction, { signals?: string[]; limits?: Record<string, unknown> }>
>;

export const matrixSignals = (m: Matrix | null | undefined, d: Direction) => m?.[d]?.signals ?? [];
export const signalOptions = (signals: readonly string[]) =>
  signals.map((s) => ({ value: s, label: t(`fwd.signal.${s}` as MessageKey) }));

const span = (s: number) =>
  s >= 86_400
    ? formatUnit(Math.round(s / 86_400), "day")
    : formatUnit(Math.round(s / 3600), "hour");

/** The vendor's limits of a direction as words, the ones that bound what comes back. */
export function limitText(limits: Record<string, unknown> | undefined): string[] {
  const n = (k: string) => (typeof limits?.[k] === "number" ? (limits[k] as number) : undefined);
  const page = n("page_size");
  const range = n("max_range_s");
  const kept = n("retention_days");
  return [
    ...(page ? [t("obsi.limit_page", { n: formatNumber(page) })] : []),
    ...(range ? [t("obsi.limit_range", { span: span(range) })] : []),
    ...(kept ? [t("obsi.limit_kept", { n: formatNumber(kept) })] : []),
    ...(limits?.rate_limit ? [String(limits.rate_limit)] : []),
  ];
}

/** Signals down, directions across: what this vendor can do, before and after installing it. */
export function MatrixGrid({ matrix }: { matrix: Matrix }) {
  const shown = DIRECTIONS.filter((d) => matrixSignals(matrix, d).length > 0);
  const limited = shown.some((d) => limitText(matrix[d]?.limits).length > 0);
  return (
    <div className="shrink-0 overflow-x-auto rounded-xl border bg-card">
      <table className="w-full min-w-[30rem] text-body">
        <caption className="sr-only">{t("obsi.matrix")}</caption>
        <thead>
          <tr className="border-b text-meta text-muted-foreground">
            <th scope="col" className="px-3 py-2 text-start font-medium">
              <span className="sr-only">{t("fwd.signals")}</span>
            </th>
            {shown.map((d) => (
              <th key={d} scope="col" className="px-3 py-2 text-start font-medium">
                {t(`obsi.dir.${d}`)}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {SIGNALS.map((s) => (
            <tr key={s} className="border-b last:border-b-0">
              <th scope="row" className="px-3 py-2 text-start font-medium">
                {t(`fwd.signal.${s}`)}
              </th>
              {shown.map((d) => (
                <td key={d} className="px-3 py-2">
                  {matrixSignals(matrix, d).includes(s) ? (
                    <Check role="img" aria-label={t("obsi.yes")} className="size-4 text-success" />
                  ) : (
                    <span className="text-muted-foreground">—</span>
                  )}
                </td>
              ))}
            </tr>
          ))}
          {limited && (
            <tr className="align-top text-meta text-muted-foreground">
              <th scope="row" className="px-3 py-2 text-start font-medium">
                {t("obsi.limits")}
              </th>
              {shown.map((d) => (
                <td key={d} className="px-3 py-2">
                  {limitText(matrix[d]?.limits).map((x) => (
                    <span key={x} className="block">
                      {x}
                    </span>
                  ))}
                </td>
              ))}
            </tr>
          )}
        </tbody>
      </table>
    </div>
  );
}

type Guide = {
  collector: string;
  alloy: string;
  env: Record<string, string>;
  notes: string[];
  token: string | null;
};

/** Ready-to-paste configuration that ships to the vendor and to Ket at once (`obs.push_guide`). */
export function PushGuide({
  envId,
  integration,
  signals: offered,
  canMint,
}: {
  envId: string;
  integration: string;
  signals: string[];
  /** keys:write: the guide can carry a fresh ingest-only key */
  canMint: boolean;
}) {
  const [signals, setSignals] = useState(offered);
  const [minted, setMinted] = useState<Guide | null>(null);
  const input = { env_id: envId, integration, signals };
  const q = useOpQuery<Guide>("obs.push_guide", input, { enabled: signals.length > 0 });
  const mint = useOpMutation<Guide>("obs.push_guide", {
    onSuccess: setMinted,
    onError: (e) => toast.error(e),
  });
  const files = (g: Guide) => [
    { id: "collector", label: "OpenTelemetry Collector", text: g.collector },
    { id: "alloy", label: "Grafana Alloy", text: g.alloy },
    {
      id: "env",
      label: t("obsi.sdk_env"),
      text: Object.entries(g.env)
        .map(([k, v]) => `${k}=${v}`)
        .join("\n"),
    },
  ];
  return (
    <Section
      title={t("obsi.push_guide")}
      wide
      actions={
        canMint && (
          <Button
            size="sm"
            variant="outline"
            loading={mint.isPending}
            onClick={() => mint.mutate({ ...input, mint_key: true })}
          >
            <KeyRound aria-hidden />
            {t("obsi.mint")}
          </Button>
        )
      }
    >
      <div className="flex flex-col gap-4">
        {minted?.token && <ShownOnce label={t("obsi.minted")} secret={minted.token} />}
        <ToggleChips
          label={t("fwd.signals")}
          options={signalOptions(offered)}
          value={signals}
          onChange={(v) => {
            // a guide without a signal is an empty pipeline
            if (v.length === 0) return;
            setMinted(null);
            setSignals(v);
          }}
        />
        <Loaded q={q}>
          {(d) => {
            const g = minted ?? d;
            return (
              <Tabs defaultValue="collector">
                <TabsList variant="segmented" aria-label={t("obsi.push_guide")}>
                  {files(g).map((f) => (
                    <TabsTab key={f.id} value={f.id}>
                      {f.label}
                    </TabsTab>
                  ))}
                </TabsList>
                {files(g).map((f) => (
                  <TabsPanel key={f.id} value={f.id}>
                    <CodeBlock label={f.label} text={f.text} />
                  </TabsPanel>
                ))}
                {g.notes.length > 0 && (
                  <ul className="flex list-disc flex-col gap-1 ps-4 text-meta text-muted-foreground">
                    {g.notes.map((n) => (
                      <li key={n}>{n}</li>
                    ))}
                  </ul>
                )}
              </Tabs>
            );
          }}
        </Loaded>
      </div>
    </Section>
  );
}

/** The settings each tab holds; Overview shows the rest. */
export const PULL_FIELDS = [
  "pull_signals",
  "pull_filter",
  "interval_s",
  "overlap_s",
  "services",
  "exclude_services",
  "max_items_per_min",
  "page_size",
];
export const FEDERATED_FIELDS = ["federated_signals"];

/** What an install pulls, how often, and what it keeps. `onSave` gets the changed config. */
export function PullForm({
  schema,
  config,
  canWrite,
  pending,
  error,
  filteredOut = [],
  onSave,
}: {
  schema: KindSchema | undefined;
  config: Record<string, unknown>;
  canWrite: boolean;
  pending: boolean;
  error: Error | null;
  /** the signals of which the last run's filter kept nothing */
  filteredOut?: string[];
  onSave: (config: Record<string, unknown>) => void;
}) {
  const value = { ...switchDefaults(schema), ...config };
  const kept = typeof config.pull_filter === "string" ? config.pull_filter : "";
  const [filter, setFilter] = useState(kept);
  const [tried, setTried] = useState<string | null>(null);
  const refused = error?.message.startsWith("pull_filter") && tried === filter ? error : null;
  return (
    <SettingsForm
      value={value}
      fields={schemaFields(schema).filter(
        (f) => PULL_FIELDS.includes(f.name) && f.name !== "pull_filter",
      )}
      disabled={!canWrite}
      pending={pending}
      // null removes the key: everything is kept again
      extra={filter.trim() === kept ? undefined : { pull_filter: filter.trim() || null }}
      onReset={() => setFilter(kept)}
      onSave={(c) => {
        setTried(filter);
        onSave(c);
      }}
    >
      <div className="col-span-full">
        <KexField
          label={t("obsi.keep_only")}
          value={filter}
          onChange={setFilter}
          disabled={!canWrite}
          variables={RULE_VARIABLES}
          error={kexError(refused?.message.replace(/^pull_filter:?\s*/, ""))}
          // on the line of the hint, so it moves nothing when the runs arrive
          hint={
            kept && filteredOut.length > 0 ? (
              <span role="status" className="text-warning-foreground">
                {t("obsi.kept_none", {
                  signals: signalOptions(filteredOut)
                    .map((o) => o.label)
                    .join(", "),
                })}
              </span>
            ) : (
              t("obsi.keep_only_hint")
            )
          }
        />
      </div>
    </SettingsForm>
  );
}

const TESTS: Record<string, { shape: string; query: Record<string, unknown>; list: string }> = {
  traces: { shape: "trace_search", query: { limit: 5 }, list: "traces" },
  logs: { shape: "log_search", query: { limit: 5 }, list: "logs" },
  metrics: { shape: "labels", query: { signal: "metrics" }, list: "names" },
};

const line = (signal: string, x: unknown): { key: string; text: string; at?: string } => {
  if (typeof x === "string") return { key: x, text: x };
  const r = x as Record<string, string | number | null>;
  return signal === "traces"
    ? {
        key: String(r.trace_id),
        text: `${r.root_service ?? "—"} ${r.root_name ?? ""}`,
        at: formatDateTime(new Date(Number(r.start_ms)).toISOString()),
      }
    : {
        key: `${r.time_ns}${r.span_id}${r.body}`,
        text: `${r.service ?? "—"} ${r.body ?? ""}`,
        at: formatDateTime(new Date(Number(r.time_ns) / 1e6).toISOString()),
      };
};

/** Asks only this source for its newest items of the last hour, the way the trace and log pages do. */
export function FederationTest({
  envId,
  source,
  signals,
}: {
  envId: string;
  source: string;
  signals: string[];
}) {
  const [picked, setPicked] = useState(signals[0] ?? "traces");
  const signal = signals.includes(picked) ? picked : (signals[0] ?? "traces");
  const test = TESTS[signal];
  const run = useOpMutation<ObsQueryResult<unknown>>("obs.query");
  const shown = run.variables as OpInput | undefined;
  const items = (run.data?.result as Record<string, unknown[]> | undefined)?.[test.list] ?? [];
  const current = shown?.shape === test.shape;
  return (
    <Section
      title={t("obsi.test_query")}
      wide
      actions={
        signals.length > 0 && (
          <span className="flex items-center gap-2">
            <Choice
              label={t("fwd.signals")}
              size="sm"
              value={signal}
              options={signalOptions(signals)}
              onChange={setPicked}
            />
            <Button
              size="sm"
              variant="outline"
              loading={run.isPending}
              onClick={() =>
                run.mutate({
                  env_id: envId,
                  shape: test.shape,
                  query: test.query,
                  sources: [source],
                })
              }
            >
              <Play aria-hidden />
              {t("obsi.run")}
            </Button>
          </span>
        )
      }
    >
      <div className="min-h-40">
        {current && run.isError ? (
          <QueryError error={run.error} className="" />
        ) : current && run.data ? (
          <div className="flex flex-col gap-3">
            <p className="flex flex-wrap items-center gap-x-3 gap-y-1 text-body">
              <SourceStatuses sources={run.data.sources} />
              {run.data.sources.map((s) => (
                <span key={s.name} className="text-muted-foreground tabular-nums">
                  {s.error ?? t("integrations.latency", { ms: formatNumber(s.took_ms) })}
                </span>
              ))}
            </p>
            {items.length === 0 ? (
              <p className="text-body text-muted-foreground">{t("obsi.test_empty")}</p>
            ) : (
              <ul className="flex flex-col divide-y">
                {items.slice(0, 10).map((x) => {
                  const l = line(signal, x);
                  return (
                    <li key={l.key} className="flex min-w-0 justify-between gap-4 py-1.5 text-body">
                      <span className="truncate font-mono text-mono">{l.text}</span>
                      {l.at && (
                        <span className="shrink-0 text-muted-foreground tabular-nums">{l.at}</span>
                      )}
                    </li>
                  );
                })}
              </ul>
            )}
          </div>
        ) : (
          <EmptyState
            level={2}
            title={signals.length > 0 ? t("obsi.test_none") : t("obsi.fed_off")}
            description={signals.length > 0 ? undefined : t("obsi.fed_off_body")}
          />
        )}
      </div>
    </Section>
  );
}
