// The execution view of a test-mode journey run (`journeys.test_run` trace, 05 §11.1.1): one row per node run with
// its port, status and duration; a custom node's row opens to its resolved input, returned data and error.

import { EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Disclosure } from "@/components/ui/disclosure";
import { JsonInspector } from "@/components/ui/json-inspector";
import { t } from "@/lib/i18n";

/** One trace entry (the engine's `trace_entry` plus a node's detail). */
export interface TraceEntry {
  node: string;
  type?: string | null;
  port?: string | null;
  status?: string;
  at?: string;
  duration_ms?: number | null;
  input?: unknown;
  data?: unknown;
  error?: unknown;
  attempt?: number;
  [k: string]: unknown;
}

export function ExecutionView({
  trace,
  names = {},
}: {
  trace: TraceEntry[] | null | undefined;
  /** display names by node type (custom nodes: their `name`) */
  names?: Record<string, string>;
}) {
  if (!trace?.length) return <EmptyState variant="no-results" title={t("journeys.runs_none")} />;
  return (
    <ol aria-label={t("journeys.executions")} className="flex flex-col divide-y rounded-lg border">
      {trace.map((r, i) => {
        const head = <Row entry={r} name={names[r.type ?? ""]} />;
        const parts = (
          [
            ["run_input", r.input],
            ["run_output", r.data],
            ["run_error", r.error],
          ] as const
        ).filter(([, v]) => v !== undefined && v !== null);
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: trace entries are positional (a node can run twice)
          <li key={i} className="px-3 py-1.5">
            {parts.length === 0 ? (
              head
            ) : (
              <Disclosure title={head} triggerClassName="w-full text-start">
                <div className="flex flex-col gap-2 py-2">
                  {parts.map(([k, v]) => (
                    <JsonInspector
                      key={k}
                      label={t(`journeys.${k}`)}
                      value={v}
                      expandDepth={2}
                      maxHeight="16rem"
                    />
                  ))}
                </div>
              </Disclosure>
            )}
          </li>
        );
      })}
    </ol>
  );
}

function Row({ entry: r, name }: { entry: TraceEntry; name?: string }) {
  return (
    <span className="flex min-h-7 w-full min-w-0 items-center gap-3 text-body">
      <span className="min-w-0 flex-1 truncate">
        <span className="font-mono text-mono">{r.node}</span>
        <span className="ms-2 text-muted-foreground">{name ?? r.type}</span>
      </span>
      {r.attempt != null && r.attempt > 1 && (
        <span className="text-meta text-muted-foreground">
          {t("journeys.run_attempt", { n: r.attempt })}
        </span>
      )}
      {r.port && (
        <span className="font-mono text-meta text-muted-foreground">
          {t("journeys.port_to", { port: r.port })}
        </span>
      )}
      <StatusBadge status={r.status} />
      <span className="w-14 text-end text-meta text-muted-foreground tabular-nums">
        {r.duration_ms == null ? "—" : `${r.duration_ms} ms`}
      </span>
    </span>
  );
}
