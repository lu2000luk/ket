// A crash alert rule's delivery history (`crash_alert_rules.deliveries`): one row per action and alert, newest
// first, with its state, attempts and last error (a failed script run shows here too).
import { useInfiniteQuery } from "@tanstack/react-query";
import { kindIcon } from "@/components/brand-icons";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useApi } from "@/lib/api";
import type { AlertRule } from "@/lib/crashes";
import { type MessageKey, t } from "@/lib/i18n";

export interface Delivery {
  id: string;
  action: number;
  event: "trigger" | "resolve";
  issue_id: string;
  short_id: string | null;
  title: string | null;
  state: "pending" | "sending" | "retrying" | "sent" | "failed" | "cancelled";
  attempt: number;
  max_attempts: number;
  error: string | null;
  inserted_at: string;
  finished_at: string | null;
}

const TONE: Record<Delivery["state"], Tone> = {
  pending: "neutral",
  sending: "info",
  retrying: "warning",
  sent: "success",
  failed: "error",
  cancelled: "neutral",
};

export function DeliveriesSheet({
  rule,
  envId,
  onOpenChange,
}: {
  rule: AlertRule | null;
  envId: string;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Sheet open={rule != null} onOpenChange={onOpenChange}>
      <SheetPopup size="lg">
        <SheetHeader>
          <SheetTitle>{rule ? t("alerts.deliveries_named", { name: rule.name }) : ""}</SheetTitle>
        </SheetHeader>
        <SheetBody>{rule && <Deliveries rule={rule} envId={envId} />}</SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function Deliveries({ rule, envId }: { rule: AlertRule; envId: string }) {
  const api = useApi();
  const input = { env_id: envId, id: rule.id, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["crash_alert_rules.deliveries", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ deliveries: Delivery[]; next: string | null }>(
        "crash_alert_rules.deliveries",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const typeOf = (d: Delivery) => String(rule.actions[d.action]?.type ?? "");
  const columns: Column<Delivery>[] = [
    {
      id: "issue",
      header: t("alerts.d_issue"),
      hideable: false,
      title: (d) => [d.title, d.error].filter(Boolean).join("\n") || undefined,
      // the last error sits under the issue: the sheet has no room for a column of its own
      cell: (d) => (
        <TwoLine
          primary={
            <>
              <span className="font-mono text-mono">{d.short_id}</span> {d.title}
            </>
          }
          secondary={d.error && <span className="text-destructive-foreground">{d.error}</span>}
        />
      ),
    },
    {
      id: "action",
      header: t("alerts.d_action"),
      className: "w-0 whitespace-nowrap",
      cell: (d) => {
        // the rule may have lost the action since
        const type = typeOf(d);
        return (
          <span className="flex items-center gap-1.5">
            {type && kindIcon(type === "msteams" ? "teams" : type)}
            {type
              ? t(`alerts.action_${type}` as MessageKey)
              : t("alerts.action_n", { n: d.action + 1 })}
          </span>
        );
      },
    },
    {
      id: "state",
      header: t("alerts.d_state"),
      className: "w-0",
      cell: (d) => (
        <StatusBadge tone={TONE[d.state]} label={t(`alerts.state_${d.state}` as MessageKey)} />
      ),
    },
    {
      id: "attempts",
      header: t("alerts.d_attempts"),
      numeric: true,
      cell: (d) => `${d.attempt}/${d.max_attempts}`,
    },
    {
      id: "time",
      header: t("alerts.d_time"),
      className: "w-0 whitespace-nowrap",
      cell: (d) => <Ago iso={d.inserted_at} />,
    },
  ];
  return (
    <div className="flex flex-col gap-3">
      <DataGrid
        id="crash-alert-deliveries"
        label={t("alerts.deliveries")}
        columns={columns}
        rows={q.data?.pages.flatMap((p) => p.deliveries)}
        rowKey={(d) => d.id}
        loading={q.isPending}
        controls={false}
        lines={2}
        empty={<EmptyState title={t("alerts.deliveries_empty")} />}
      />
      <LoadMore q={q} />
    </div>
  );
}
