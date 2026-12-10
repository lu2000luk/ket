// Federated sources (21 §4.4–§4.5): the Sources picker of `/traces` and `/logs` (Ket's own tables plus every
// federated integration and peer, all by default, `?sources=` in the URL), the source chip of a federated row or span
// and the per-source status line of a federated trace.
import { Database, Server } from "lucide-react";
import { kindIcon } from "@/components/brand-icons";
import { useUrlSearch } from "@/components/filter-bar";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Picker } from "@/components/ui/picker";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  federatedPick,
  type ObsQueryResult,
  type ObsSource,
  type ObsSourceStatus,
  parseSources,
} from "@/lib/otel";
import { cn } from "@/lib/utils";

/** The sources of the env that answer `signal` (Ket's own first), and the `?sources=` pick. */
export function useObsSources(envId: string, signal: "traces" | "logs", enabled = true) {
  const q = useOpQuery<{ sources: ObsSource[] }>(
    "obs.sources",
    { env_id: envId },
    { enabled, staleTime: 60_000 },
  );
  const { search } = useUrlSearch();
  const available = (q.data?.sources ?? []).filter((s) => s.signals.includes(signal));
  const picked = parseSources(search.sources)?.filter((n) => available.some((s) => s.name === n));
  const pick = picked?.length ? picked : undefined;
  return { available, picked: pick, federated: q.isSuccess && federatedPick(available, pick) };
}

/** The federated read of a list page: `obs.query` over the picked sources, only when `enabled`. */
export function useFederatedQuery<R>(
  envId: string,
  shape: "trace_search" | "log_search",
  query: Record<string, unknown>,
  sources: string[] | undefined,
  opts: { enabled: boolean; live: boolean },
) {
  return useOpQuery<ObsQueryResult<R>>(
    "obs.query",
    { env_id: envId, shape, query, ...(sources && { sources }) },
    {
      enabled: opts.enabled,
      staleTime: opts.live ? 0 : 15_000,
      // remote vendors are rate limited and the moving window misses the answer cache: poll at its default TTL
      refetchInterval: opts.live ? 30_000 : false,
    },
  );
}

/** Says when a federated read came back without every source. */
export function PartialNotice({ result }: { result: ObsQueryResult<unknown> | undefined }) {
  if (!result?.partial) return null;
  const failed = result.sources.filter((s) => s.status !== "ok");
  return (
    <Alert variant="warning" className="py-2">
      <AlertDescription className="flex-row flex-wrap items-center gap-x-3 gap-y-1">
        <span>{t("obs.partial")}</span>
        {failed.length > 0 && <SourceStatuses sources={failed} />}
      </AlertDescription>
    </Alert>
  );
}

export const sourceLabel = (name: string) => (name === "local" ? t("obs.source_local") : name);

/** The Sources picker; nothing when Ket's own tables are the only source. */
export function SourcesPicker({
  available,
  picked,
}: {
  available: ObsSource[];
  picked: string[] | undefined;
}) {
  const { set } = useUrlSearch();
  if (available.length < 2) return null;
  const all = available.map((s) => s.name);
  return (
    <Picker
      multiple
      size="sm"
      className="w-44"
      label={t("obs.sources")}
      placeholder={t("obs.sources")}
      value={picked ?? all}
      options={available.map((s) => ({
        value: s.name,
        label: sourceLabel(s.name),
        hint: s.type === "local" || s.kind === s.name ? undefined : s.kind,
        icon:
          s.type === "local" ? (
            <Database aria-hidden className="size-4 shrink-0" />
          ) : s.type === "peer" ? (
            <Server aria-hidden className="size-4 shrink-0" />
          ) : (
            kindIcon(s.kind)
          ),
      }))}
      onChange={(v) =>
        set({ sources: v.length === 0 || v.length === all.length ? undefined : v.join(",") })
      }
    />
  );
}

/** A borderless muted chip naming where a row or span came from. */
export function SourceChip({
  name,
  kind,
  className,
}: {
  name: string;
  kind?: string;
  className?: string;
}) {
  return (
    <span
      data-slot="source-chip"
      title={t("obs.from_source", { source: sourceLabel(name) })}
      className={cn(
        "inline-flex h-5 min-w-0 max-w-40 shrink-0 items-center gap-1 rounded-sm bg-muted px-1.5 font-medium text-meta text-muted-foreground [&_svg]:size-3 [&_svg]:shrink-0",
        className,
      )}
    >
      {kind && kindIcon(kind)}
      <span className="truncate">{sourceLabel(name)}</span>
    </span>
  );
}

const TONE: Record<ObsSourceStatus["status"], string> = {
  ok: "bg-success",
  error: "bg-destructive",
  timeout: "bg-warning",
  skipped: "bg-muted-foreground",
};

/** The sources a federated read asked, each with a status dot; failures say why on hover. */
export function SourceStatuses({ sources }: { sources: ObsSourceStatus[] }) {
  return (
    <span className="inline-flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1">
      {sources.map((s) => (
        <span
          key={s.name}
          className="inline-flex min-w-0 items-center gap-1.5"
          title={
            s.error
              ? `${sourceLabel(s.name)}: ${s.error}`
              : t("obs.source_items", { source: sourceLabel(s.name), n: s.items })
          }
        >
          <span aria-hidden className={cn("size-1.5 shrink-0 rounded-full", TONE[s.status])} />
          <span className="max-w-32 truncate">{sourceLabel(s.name)}</span>
          {s.status !== "ok" && (
            <span className="text-muted-foreground">{t(`obs.status.${s.status}`)}</span>
          )}
        </span>
      ))}
    </span>
  );
}
