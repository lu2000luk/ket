// The panel's conversation history (owner item 3c): the env's runs the member sees (own and shared), newest first,
// searched by title on the server (`agent.runs_list` q), narrowed by status and to the member's own, and paged
// over the run list's cursor as the list scrolls. Opens with the search focused; arrows move, Enter opens.
import { Popover as PopoverPrimitive } from "@base-ui/react/popover";
import { History } from "lucide-react";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Command,
  CommandEmpty,
  CommandInput,
  CommandItem,
  CommandList,
} from "@/components/ui/command";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Spinner } from "@/components/ui/spinner";
import { Tip } from "@/components/ui/tooltip";
import type { AgentRun, RunStatus } from "@/lib/agent";
import { useDebounced, useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { cn, popupMotion } from "@/lib/utils";
import { Ago, RunStatusBadge } from "./parts";

export const RUN_STATUSES: RunStatus[] = [
  "running",
  "awaiting_approval",
  "awaiting_input",
  "completed",
  "stopped_limit",
  "cancelled",
  "failed",
  "interrupted",
];

const ANY = "any";
const PAGE = 30;

export function RunHistory({
  envId,
  current,
  onPick,
}: {
  envId: string;
  current: string | null;
  onPick: (run: AgentRun) => void;
}) {
  const [open, setOpen] = useState(false);
  const [q, setQ] = useState("");
  const [status, setStatus] = useState<string>(ANY);
  const [mine, setMine] = useState(false);
  const search = useDebounced(q.trim(), 250);
  const runs = useOpPages<{ runs: AgentRun[]; next: string | null }>(
    "agent.runs_list",
    {
      env_id: envId,
      limit: PAGE,
      ...(search ? { q: search } : {}),
      ...(status !== ANY ? { status } : {}),
      ...(mine ? { mine: true } : {}),
    },
    { enabled: open },
  );
  const rows = runs.data?.pages.flatMap((p) => p.runs) ?? [];
  const filtered = !!search || status !== ANY || mine;
  // the next page once the list is scrolled near its end
  const onScroll = (e: React.UIEvent<HTMLDivElement>) => {
    const el = e.currentTarget;
    if (
      el.scrollTop + el.clientHeight >= el.scrollHeight - 48 &&
      runs.hasNextPage &&
      !runs.isFetchingNextPage
    )
      void runs.fetchNextPage();
  };

  return (
    <PopoverPrimitive.Root open={open} onOpenChange={setOpen}>
      <Tip label={t("agent.history")}>
        <PopoverPrimitive.Trigger
          render={<Button size="icon-sm" variant="ghost" tooltip={false} />}
          aria-label={t("agent.history")}
        >
          <History aria-hidden className="size-4" />
        </PopoverPrimitive.Trigger>
      </Tip>
      <PopoverPrimitive.Portal>
        <PopoverPrimitive.Positioner className="z-50" side="bottom" align="end" sideOffset={4}>
          <PopoverPrimitive.Popup
            aria-label={t("agent.history")}
            className={cn(
              popupMotion,
              "flex w-80 flex-col overflow-hidden rounded-xl border border-popover-border bg-popover text-popover-foreground outline-none",
            )}
          >
            <Command
              items={rows}
              mode="none"
              value={q}
              onValueChange={setQ}
              itemToStringValue={(r) => (r as AgentRun).title ?? ""}
            >
              <CommandInput
                placeholder={t("agent.history_search")}
                aria-label={t("agent.history_search")}
                size="default"
              />
              <div className="flex items-center gap-2 border-t px-2 py-1.5">
                <Select
                  items={[
                    { value: ANY, label: t("agent.any_status") },
                    ...RUN_STATUSES.map((s) => ({
                      value: s,
                      label: t(`agent.run.${s}` as MessageKey),
                    })),
                  ]}
                  value={status}
                  onValueChange={(v) => setStatus(String(v ?? ANY))}
                >
                  <SelectTrigger
                    size="sm"
                    aria-label={t("agent.filter_status")}
                    className="w-auto min-w-0 flex-1"
                  >
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    <SelectItem value={ANY}>{t("agent.any_status")}</SelectItem>
                    {RUN_STATUSES.map((s) => (
                      <SelectItem key={s} value={s}>
                        {t(`agent.run.${s}` as MessageKey)}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
                <Button
                  size="sm"
                  variant={mine ? "secondary" : "outline"}
                  aria-pressed={mine}
                  onClick={() => setMine((m) => !m)}
                >
                  {t("agent.history_mine")}
                </Button>
              </div>
              <div
                className="max-h-96 overflow-y-auto border-t"
                onScroll={onScroll}
                data-testid="agent-history-list"
              >
                {runs.isPending ? (
                  <div className="flex justify-center py-6">
                    <Spinner />
                  </div>
                ) : (
                  <CommandEmpty>
                    {filtered ? t("agent.no_results") : t("agent.history_empty")}
                  </CommandEmpty>
                )}
                <CommandList className="not-empty:p-1">
                  {(r: AgentRun) => (
                    <CommandItem
                      key={r.id}
                      value={r}
                      aria-current={r.id === current || undefined}
                      className="items-start"
                      onClick={() => {
                        setOpen(false);
                        onPick(r);
                      }}
                    >
                      <span className="flex min-w-0 flex-1 flex-col gap-0.5">
                        <span className={cn("truncate", r.id === current && "font-medium")}>
                          {r.title || t("agent.untitled")}
                        </span>
                        <span className="flex min-w-0 items-center gap-1.5 text-meta text-muted-foreground">
                          <RunStatusBadge status={r.status} />
                          <Ago iso={r.updated_at} />
                        </span>
                      </span>
                    </CommandItem>
                  )}
                </CommandList>
                {runs.isFetchingNextPage && (
                  <div className="flex justify-center pb-2">
                    <Spinner />
                  </div>
                )}
              </div>
            </Command>
          </PopoverPrimitive.Popup>
        </PopoverPrimitive.Positioner>
      </PopoverPrimitive.Portal>
    </PopoverPrimitive.Root>
  );
}
