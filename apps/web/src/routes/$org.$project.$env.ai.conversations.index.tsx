// AI conversations (08 §2.5 `/ai/conversations`, 04 §9): the env's conversations last seen first through
// ai_conversations.list, filtered by user (`?user_id=`), with turns, messages, tokens, cost and whether an override is
// set; a row opens the conversation timeline.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Search } from "lucide-react";
import { useEffect, useState } from "react";
import { Ago, aiBase, Cost, Mono } from "@/components/ai-obs/parts";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { formatKpi } from "@/components/kpi";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { Conversation } from "@/lib/ai-obs";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/conversations/")({
  component: ConversationsPage,
});

export const hasOverride = (c: Conversation) =>
  !!(c.model_override || c.effort_override || Object.keys(c.params_override ?? {}).length);

function ConversationsPage() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const [user, setUser] = useUrlFilter("user_id");
  const [typed, setTyped] = useState(user ?? "");
  const debounced = useDebounced(typed.trim());
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if (debounced !== (user ?? "")) setUser(debounced || undefined);
  }, [debounced]);

  const q = useOpPages<{ conversations: Conversation[]; next: string | null }>(
    "ai_conversations.list",
    { env_id: env.id, limit: 50, ...(user ? { user_id: user } : {}) },
  );
  const rows = q.data?.pages.flatMap((p) => p.conversations ?? []);
  const open = (c: Conversation) =>
    void navigate({ to: `${base}/conversations/${encodeURIComponent(c.id)}` as "/" });

  const columns: Column<Conversation>[] = [
    {
      id: "name",
      header: t("aio.conversation"),
      cell: (c) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate">{c.external_id ?? c.id}</span>
          {hasOverride(c) && <StatusBadge tone="brand" label={t("aio.override")} />}
          {c.ended_at && <StatusBadge status="closed" label={t("aio.ended")} />}
        </span>
      ),
      title: (c) => c.external_id ?? c.id,
    },
    {
      id: "user",
      header: t("aio.user"),
      cell: (c) => (c.user_id ? <Mono>{c.user_id}</Mono> : "—"),
      className: "w-48",
    },
    { id: "turns", header: t("aio.turns"), numeric: true, cell: (c) => formatNumber(c.turns ?? 0) },
    {
      id: "messages",
      header: t("aio.messages"),
      numeric: true,
      cell: (c) => formatNumber(c.messages ?? 0),
      defaultHidden: true,
    },
    {
      id: "tokens",
      header: t("aio.tokens"),
      numeric: true,
      cell: (c) => (
        <span title={formatNumber(c.usage?.tokens ?? 0)}>{formatKpi(c.usage?.tokens ?? 0)}</span>
      ),
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (c) => <Cost micros={c.usage?.cost_micros} />,
    },
    {
      id: "last",
      header: t("aio.last_seen"),
      cell: (c) => <Ago iso={c.last_seen_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];

  return (
    <Page>
      <PageHeader title={t("aio.conversations_title")} description={t("aio.conversations_body")} />
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-conversations"
          label={t("aio.conversations_title")}
          columns={columns}
          rows={rows}
          rowKey={(c) => c.id}
          loading={q.isPending}
          onOpen={open}
          toolbar={
            <div className="relative">
              <Search
                aria-hidden
                className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
              />
              <Input
                size="sm"
                value={typed}
                onChange={(e) => setTyped(e.target.value)}
                placeholder={t("aio.filter_user")}
                aria-label={t("aio.filter_user")}
                className="w-60 ps-6"
              />
            </div>
          }
          empty={
            user ? (
              <EmptyState
                variant="no-results"
                title={t("aio.conversations_none_match")}
                action={
                  <Button size="sm" variant="outline" onClick={() => setTyped("")}>
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                title={t("aio.conversations_empty")}
                description={t("aio.conversations_empty_body")}
                action={
                  <code className="rounded-md border bg-muted px-2 py-1 font-mono text-mono">
                    ket-conversation-id: c_123
                  </code>
                }
              />
            )
          }
          footer={<LoadMore q={q} />}
        />
      )}
    </Page>
  );
}
