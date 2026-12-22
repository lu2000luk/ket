// AI conversations (08 §2.5 `/ai/conversations`, 04 §9): the env's conversations last seen first through
// ai_conversations.list, searched by id or usr_ id (`?q=`) and filtered by provider, alias and the user / key scopes links set;
// each row shows how the conversation was identified, the provider/model it is pinned to and its prompt-cache hits.
// With "Store conversations" off the list is rebuilt from the request log (owner item 3i). A row opens the timeline.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Search } from "lucide-react";
import { useEffect, useState } from "react";
import { useProviders } from "@/components/ai/parts";
import { Ago, aiBase, Cost, IdentifiedBy, Mono, Pinned, QLink } from "@/components/ai-obs/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, type FilterDef, useUrlFilter, useUrlSearch } from "@/components/filter-bar";
import { formatKpi } from "@/components/kpi";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { Conversation } from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/conversations/")({
  component: ConversationsPage,
});

export const hasOverride = (c: Conversation) =>
  !!(c.model_override || c.effort_override || Object.keys(c.params_override ?? {}).length);

/** URL filters passed to ai_conversations.list as they are */
const FILTERS = ["provider_id", "alias_id", "user_id", "key_id"] as const;
/** set only by links (the user page, a conversation's facts): a chip, no picker */
const SCOPES = ["user_id"] as const;

function ConversationsPage() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const { search, set } = useUrlSearch();
  const [qParam, setQ] = useUrlFilter("q");
  const [typed, setTyped] = useState(qParam ?? "");
  const debounced = useDebounced(typed.trim());
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if (debounced !== (qParam ?? "")) setQ(debounced || undefined);
  }, [debounced]);

  const providers = useProviders();
  const aliases = useOpQuery<{ aliases?: { id?: string; slug?: string }[] }>("ai_aliases.list", {
    project_id: project.id,
    limit: 200,
  });
  const keys = useOpQuery<{ virtual_keys?: { id: string; name: string }[] }>(
    "ai_virtual_keys.list",
    { env_id: env.id, limit: 200 },
  );
  const keyOptions = (keys.data?.virtual_keys ?? []).map((k) => ({ value: k.id, label: k.name }));
  // a key a link named (an sk key, or one past the first page) still shows as its id
  if (search.key_id && !keyOptions.some((o) => o.value === search.key_id))
    keyOptions.push({ value: String(search.key_id), label: String(search.key_id) });
  const filterInput = Object.fromEntries(
    FILTERS.filter((k) => search[k]).map((k) => [k, String(search[k])]),
  );
  const q = useOpPages<{
    conversations: Conversation[];
    next: string | null;
    source?: "stored" | "requests";
  }>("ai_conversations.list", {
    env_id: env.id,
    limit: 50,
    ...filterInput,
    // a typed or pasted usr_ id finds that user's conversations
    ...(qParam ? (qParam.startsWith("usr_") ? { user_id: qParam } : { q: qParam }) : {}),
  });
  const rows = q.data?.pages.flatMap((p) => p.conversations ?? []);
  const derived = q.data?.pages[0]?.source === "requests";
  const open = (c: Conversation) =>
    void navigate({ to: `${base}/conversations/${encodeURIComponent(c.id)}` as "/" });
  const filtered = !!qParam || Object.keys(filterInput).length > 0;

  const defs: FilterDef[] = [
    {
      key: "provider_id",
      label: t("aio.group_provider"),
      options: (providers.data?.providers ?? []).map((p) => ({
        value: p.id,
        label: p.name || p.slug,
      })),
    },
    {
      key: "alias_id",
      label: t("aio.alias"),
      options: (aliases.data?.aliases ?? [])
        .filter((a) => a.id)
        .map((a) => ({ value: a.id as string, label: a.slug ?? (a.id as string) })),
    },
    { key: "key_id", label: t("aio.key"), options: keyOptions },
    ...SCOPES.filter((k) => search[k]).map((k) => ({
      key: k,
      label: t(`aio.scope_${k}`),
      options: [{ value: String(search[k]), label: String(search[k]) }],
    })),
  ];
  const loading = providers.isPending || aliases.isPending;
  const filters = defs.filter((f) => f.options.length > 0 || loading);

  const columns: Column<Conversation>[] = [
    {
      id: "name",
      header: t("aio.conversation"),
      cell: (c) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate">{c.external_id ?? c.id}</span>
          {hasOverride(c) ? (
            <StatusBadge tone="brand" label={t("aio.override")} />
          ) : c.ended_at ? (
            <StatusBadge status="closed" label={t("aio.ended")} />
          ) : null}
        </span>
      ),
      title: (c) => c.external_id ?? c.id,
    },
    {
      id: "identified",
      header: t("aio.identified_by"),
      cell: (c) => <IdentifiedBy value={c.identified_by} />,
      className: "w-36",
    },
    {
      id: "pinned",
      header: t("aio.pinned_to"),
      cell: (c) => <Pinned c={c} />,
      title: (c) => [c.provider, c.upstream_model].filter(Boolean).join(" / "),
      className: "w-56",
    },
    {
      id: "user",
      header: t("aio.user"),
      cell: (c) => (c.user_id ? <Mono>{c.user_id}</Mono> : "—"),
      className: "w-48",
      defaultHidden: true,
    },
    { id: "turns", header: t("aio.turns"), numeric: true, cell: (c) => formatNumber(c.turns ?? 0) },
    {
      id: "cache",
      header: t("aio.cache_hits"),
      numeric: true,
      cell: (c) => (c.turns ? `${Math.round(((c.cache_hits ?? 0) / c.turns) * 100)}%` : "–"),
      title: (c) =>
        t("aio.cache_hits_of", {
          hits: formatNumber(c.cache_hits ?? 0),
          turns: formatNumber(c.turns ?? 0),
        }),
    },
    {
      id: "messages",
      header: t("aio.messages"),
      numeric: true,
      cell: (c) => (c.messages == null ? "–" : formatNumber(c.messages)),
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
      <PageHeader
        title={t("aio.conversations_title")}
        description={
          derived ? (
            <>
              {t("aio.storage_off")}
              {" · "}
              <QLink
                href={`${base}/settings`}
                className="text-foreground underline-offset-4 hover:underline"
              >
                {t("aio.storage_settings")}
              </QLink>
            </>
          ) : undefined
        }
      />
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
            <FilterBar filters={filters}>
              <div className="relative">
                <Search
                  aria-hidden
                  className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
                />
                <Input
                  size="sm"
                  value={typed}
                  onChange={(e) => setTyped(e.target.value)}
                  placeholder={t("aio.search_conversation")}
                  aria-label={t("aio.search_conversation")}
                  className="w-60 ps-6"
                />
              </div>
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={
                  search.user_id
                    ? t("aio.conversations_none_match")
                    : t("aio.conversations_none_found")
                }
                action={
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={() => {
                      setTyped("");
                      set(Object.fromEntries([...FILTERS, "q"].map((k) => [k, undefined])));
                    }}
                  >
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
          paging={q}
        />
      )}
    </Page>
  );
}
