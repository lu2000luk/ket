// Result cache info (02 §10.8): what `meta` says about the last run (cached, computed at, query time, rows read,
// sampling, rollup), the env's per-node cache stats (`insights.cache_stats`) and clearing it (`insights.cache_clear`).
import { useQueryClient } from "@tanstack/react-query";
import { Database } from "lucide-react";
import { useState } from "react";
import { fmtCompact, fmtRatio } from "@/components/charts/format";
import { ErrorFix } from "@/components/error-fix";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import type { QueryMeta } from "@/lib/insights/types";
import { toast } from "@/lib/toast";
import { ConfirmDialog } from "./dialogs";

export function CacheInfo({ meta }: { meta: QueryMeta }) {
  return (
    <ul
      className="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground tabular-nums"
      aria-label={t("cache.info")}
    >
      <li>
        <StatusBadge
          tone={meta.cached ? "info" : "neutral"}
          label={meta.cached ? t("cache.cached") : t("cache.fresh")}
        />
      </li>
      {meta.computed_at && (
        <li title={formatDateTime(meta.computed_at)}>
          {t("cache.computed_at", { at: formatAgo(meta.computed_at) })}
        </li>
      )}
      {meta.query_ms != null && <li>{t("cache.query_ms", { ms: fmtCompact(meta.query_ms) })}</li>}
      {meta.rows_read != null && (
        <li>{t("cache.rows_read", { rows: fmtCompact(meta.rows_read) })}</li>
      )}
      {meta.rollup && <li>{t("cache.rollup", { name: meta.rollup })}</li>}
      {(meta.sampled != null || meta.auto_sampled) && (
        <li>
          <StatusBadge
            tone="warning"
            label={t("cache.sampled", { fraction: fmtRatio(meta.sampled ?? 0.1) })}
          />
        </li>
      )}
    </ul>
  );
}

interface NodeStats {
  node: string;
  entries: number;
  bytes: number;
  hits: number;
  misses: number;
  refreshes: number;
  hot: number;
}

function Stats({ envId }: { envId: string }) {
  const q = useOpQuery<{ nodes?: NodeStats[] }>(
    "insights.cache_stats",
    { env_id: envId },
    { staleTime: 0 },
  );
  if (q.isPending) return <Skeleton className="h-16 w-full" />;
  if (q.isError) return <ErrorFix error={q.error} className="text-sm" />;
  return (
    <table className="w-full text-xs" aria-label={t("cache.stats")}>
      <thead>
        <tr>
          <th scope="col" className="text-start font-medium">
            {t("cache.node")}
          </th>
          <th scope="col" className="text-end font-medium">
            {t("cache.entries")}
          </th>
          <th scope="col" className="text-end font-medium">
            {t("cache.size")}
          </th>
          <th scope="col" className="text-end font-medium">
            {t("cache.hit_rate")}
          </th>
          <th scope="col" className="text-end font-medium">
            {t("cache.hot")}
          </th>
        </tr>
      </thead>
      <tbody>
        {(q.data?.nodes ?? []).map((n) => (
          <tr key={n.node}>
            <td className="font-mono">{n.node}</td>
            <td className="text-end tabular-nums">{fmtCompact(n.entries)}</td>
            <td className="text-end tabular-nums">
              {t("cache.kb", { n: fmtCompact(Math.round(n.bytes / 1024)) })}
            </td>
            <td className="text-end tabular-nums">
              {fmtRatio(n.hits + n.misses ? n.hits / (n.hits + n.misses) : null)}
            </td>
            <td className="text-end tabular-nums">{fmtCompact(n.hot)}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

export function CacheMenu({ envId, canClear }: { envId: string; canClear: boolean }) {
  const qc = useQueryClient();
  const [confirm, setConfirm] = useState(false);
  const clear = useOpMutation("insights.cache_clear", {
    onSuccess: async () => {
      setConfirm(false);
      toast.success(t("cache.cleared"));
      await qc.invalidateQueries({ queryKey: ["insights.query"] });
    },
    onError: (e) => toast.error(e),
  });
  return (
    <>
      <Popover>
        <PopoverTrigger render={<Button variant="ghost" size="sm" />}>
          <Database aria-hidden />
          {t("cache.title")}
        </PopoverTrigger>
        <PopoverPopup className="w-96">
          <PopoverTitle>{t("cache.stats")}</PopoverTitle>
          <div className="mt-2 flex flex-col gap-3">
            <Stats envId={envId} />
            {canClear && (
              <Button variant="destructive-outline" size="sm" onClick={() => setConfirm(true)}>
                {t("cache.clear")}
              </Button>
            )}
          </div>
        </PopoverPopup>
      </Popover>
      <ConfirmDialog
        open={confirm}
        title={t("cache.clear_title")}
        body={t("cache.clear_body")}
        action={t("cache.clear")}
        onClose={() => setConfirm(false)}
        onConfirm={() => clear.mutate({ env_id: envId })}
      />
    </>
  );
}
