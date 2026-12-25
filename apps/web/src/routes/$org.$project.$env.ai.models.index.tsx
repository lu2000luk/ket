// Model aliases (08 §2.5 `/ai/models`, 04 §6.2, §18.2): the project's aliases with their kind and this
// environment's targets; a row opens the alias page (targets editor per env). Hub tabs: aliases, catalog, presets.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { AliasSheet, kindFilter } from "@/components/ai/alias-sheet";
import { Mono, useAiBase, useHubTabs, useProviders } from "@/components/ai/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { Alias } from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/models/")({ component: AliasesPage });

function AliasesPage() {
  const { project, env } = Route.useRouteContext();
  const tabs = useHubTabs("models");
  const base = useAiBase();
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);
  const [kind, setKind] = useUrlFilter("kind");
  const [search, setSearch] = useState("");
  const needle = useDebounced(search.trim(), 250);
  const q = useOpPages<{ aliases: Alias[]; next: string | null; total?: number | null }>(
    "ai_aliases.list",
    {
      project_id: project.id,
      limit: 100,
      ...(kind ? { kind } : {}),
      ...(needle ? { q: needle } : {}),
    },
  );
  const providers = useProviders();
  const slugOf = new Map((providers.data?.providers ?? []).map((p) => [p.id, p.slug]));
  const canWrite = can(project, "ai:write");
  const remove = useOpMutation("ai_aliases.delete", { onError: (e) => toast.error(e) });
  const rows = q.data?.pages.flatMap((p) => p.aliases) ?? [];
  const href = (a: Alias) => `${base}/models/${encodeURIComponent(a.slug)}`;
  const here = (a: Alias) => a.mappings.find((m) => m.env_id === env.id);

  const columns: Column<Alias>[] = [
    {
      id: "alias",
      header: t("ai.alias"),
      hideable: false,
      title: (a) => a.description ?? a.slug,
      cell: (a) => (
        <Link
          to={href(a) as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <TwoLine
            primary={<span className="font-medium font-mono">{a.slug}</span>}
            secondary={a.description}
          />
        </Link>
      ),
    },
    {
      id: "kind",
      header: t("ai.kind"),
      cell: (a) => (
        <div className="flex gap-1">
          <Badge variant="outline">{t(`ai.kind_${a.kind}`)}</Badge>
          {a.reserved && <Badge variant="secondary">{t("ai.reserved")}</Badge>}
        </div>
      ),
    },
    {
      id: "targets",
      header: t("ai.targets_in", { env: env.name }),
      className: "max-w-80",
      cell: (a) => {
        const m = here(a);
        if (!m || m.targets.length === 0)
          return <span className="text-muted-foreground">{t("ai.unmapped")}</span>;
        const first = m.targets[0];
        return (
          <div className="flex min-w-0 items-center gap-2">
            <Mono>{`${slugOf.get(first.provider_id) ?? first.provider_id}/${first.upstream_model}`}</Mono>
            {m.targets.length > 1 && (
              <span className="shrink-0 text-muted-foreground text-xs tabular-nums">
                {t("ai.more_targets", { n: m.targets.length - 1 })}
              </span>
            )}
          </div>
        );
      },
    },
    {
      id: "strategy",
      header: t("ai.strategy"),
      cell: (a) => {
        const m = here(a);
        return m ? (
          <span className="text-sm">{t(`ai.strategy_${m.strategy}`)}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        );
      },
    },
    {
      id: "envs",
      header: t("ai.mapped_envs"),
      numeric: true,
      cell: (a) => `${a.mappings.length}/${project.environments.length}`,
    },
    {
      id: "tags",
      header: t("ai.tags"),
      defaultHidden: !rows.some((a) => a.tags.length),
      cell: (a) => (
        <div className="flex max-w-60 flex-wrap gap-1">
          {a.tags.map((x) => (
            <Badge key={x} variant="secondary">
              {x}
            </Badge>
          ))}
        </div>
      ),
    },
    {
      id: "updated",
      header: t("ai.updated"),
      cell: (a) =>
        a.updated_at ? (
          <span className="text-muted-foreground text-xs" title={a.updated_at}>
            {formatAgo(a.updated_at)}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.models_title")}
        tabs={tabs}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setCreate(true)}>
                <Plus aria-hidden />
                {t("ai.alias_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="ai-aliases"
          label={t("ai.models_title")}
          lines={2}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          paging={q}
          rowKey={(a) => a.slug}
          loading={q.isPending}
          onOpen={(a) => void navigate({ href: href(a) })}
          rowActions={(a) => [
            copyAction("copy-name", t("menu.copy_name"), a.slug),
            canWrite &&
              !a.reserved && {
                id: "delete",
                label: t("ai.alias_delete"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("ai.alias_delete_title", { slug: a.slug }),
                  description: t("ai.alias_delete_body"),
                },
                onSelect: () =>
                  remove
                    .mutateAsync({ project_id: project.id, alias: a.slug })
                    .then(() => void toast.success(t("ai.alias_deleted", { slug: a.slug }))),
              },
          ]}
          toolbar={
            <FilterBar filters={[kindFilter]} className="flex-1">
              <Input
                type="search"
                aria-label={t("ai.search_aliases")}
                placeholder={t("ai.search_aliases")}
                className="max-w-sm"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </FilterBar>
          }
          empty={
            <EmptyState
              firstRun
              variant={needle || kind ? "no-results" : "first-run"}
              title={needle || kind ? t("ai.none_match") : t("ai.aliases_none")}
              description={needle || kind ? undefined : t("ai.aliases_none_body")}
              action={
                needle || kind ? (
                  <Button
                    variant="outline"
                    onClick={() => {
                      setSearch("");
                      setKind(undefined);
                    }}
                  >
                    {t("ai.clear_filters")}
                  </Button>
                ) : (
                  canWrite && (
                    <Button onClick={() => setCreate(true)}>
                      <Plus aria-hidden />
                      {t("ai.alias_new")}
                    </Button>
                  )
                )
              }
            />
          }
        />
      )}
      {create && <AliasSheet alias={null} onClose={() => setCreate(false)} />}
    </Page>
  );
}
