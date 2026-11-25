// Model catalog (04 §6.1, §18.2): every model of the environment's providers with kind, context, prices and
// capabilities; filters by kind, capability and provider (URL chips) and search; the per-model direct access
// toggle (ai_direct_models.set); a sheet with the full row, the client-abort action and the project override editor
// (ai_catalog.override); "Sync now" (ai_catalog.sync).
import { createFileRoute } from "@tanstack/react-router";
import { RefreshCw } from "lucide-react";
import { useState } from "react";
import { kindFilter } from "@/components/ai/alias-sheet";
import {
  Facts,
  FieldGroup,
  JsonField,
  KexField,
  Mono,
  SaveError,
  SelectField,
  SheetForm,
  useHubTabs,
  useProviders,
} from "@/components/ai/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { type AbortPolicy, CAPABILITIES, type CatalogModel, parseJson, perMtok } from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/catalog")({ component: CatalogPage });

const ctx = (n: number | undefined) =>
  n == null
    ? "—"
    : n >= 1_000_000
      ? `${n / 1_000_000}M`
      : n >= 1000
        ? `${Math.round(n / 1000)}K`
        : `${n}`;

function CatalogPage() {
  const { org, project, env } = Route.useRouteContext();
  const tabs = useHubTabs("models");
  const providers = useProviders();
  const [kind] = useUrlFilter("kind");
  const [capability] = useUrlFilter("capability");
  const [provider] = useUrlFilter("provider");
  const [search, setSearch] = useState("");
  const q = useDebounced(search.trim(), 250);
  const [open, setOpen] = useState<CatalogModel | null>(null);
  const admin = can(project, "ai:admin");
  const input = {
    env_id: env.id,
    limit: 100,
    ...(kind ? { kind } : {}),
    ...(capability ? { capability } : {}),
    ...(provider ? { provider_id: provider } : {}),
    ...(q ? { q } : {}),
  };
  const list = useOpPages<{ models: CatalogModel[]; next: string | null }>(
    "ai_catalog.list",
    input,
  );
  const rows = list.data?.pages.flatMap((p) => p.models) ?? [];
  const filtered = !!(kind || capability || provider || q);

  const sync = useOpMutation<{ models: number; changed: number; removed: number }>(
    "ai_catalog.sync",
    {
      onSuccess: (r) =>
        toast.success(
          t("ai.synced"),
          t("ai.synced_body", { models: r.models, changed: r.changed, removed: r.removed }),
        ),
      onError: (e) => toast.error(e),
    },
  );

  const columns: Column<CatalogModel>[] = [
    {
      id: "model",
      header: t("ai.model"),
      hideable: false,
      title: (m) => m.model,
      cell: (m) => (
        <div className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{m.data.name ?? m.upstream_model}</span>
          <Mono className="text-muted-foreground">{m.model}</Mono>
        </div>
      ),
    },
    {
      id: "kind",
      className: "max-lg:hidden",
      header: t("ai.kind"),
      cell: (m) => <Badge variant="outline">{t(`ai.kind_${m.data.kind ?? "chat"}`)}</Badge>,
    },
    {
      id: "context",
      // low priority below lg, so the row's main values stay on screen (DESIGN.md checklist 22)
      className: "max-lg:hidden",
      header: t("ai.context"),
      numeric: true,
      unit: t("ai.tokens_unit"),
      title: (m) => (m.data.context_window ? formatNumber(m.data.context_window) : undefined),
      cell: (m) => ctx(m.data.context_window),
    },
    {
      id: "input",
      header: t("ai.price_input"),
      numeric: true,
      unit: t("ai.per_mtok"),
      cell: (m) => perMtok(m.data.price_input),
    },
    {
      id: "output",
      header: t("ai.price_output"),
      numeric: true,
      unit: t("ai.per_mtok"),
      cell: (m) =>
        m.data.kind === "decision" && m.data.price_output === 0 ? (
          <Badge variant="success">{t("ai.output_free")}</Badge>
        ) : (
          perMtok(m.data.price_output)
        ),
    },
    {
      id: "cache_read",
      header: t("ai.price_cache_read"),
      numeric: true,
      unit: t("ai.per_mtok"),
      defaultHidden: true,
      cell: (m) => perMtok(m.data.price_cache_read),
    },
    {
      id: "caps",
      header: t("ai.capabilities"),
      className: "max-w-72",
      cell: (m) => (
        <div className="flex items-center gap-1">
          {(m.data.capabilities ?? []).slice(0, 2).map((c) => (
            <Badge key={c} variant="secondary" className="font-mono">
              {c}
            </Badge>
          ))}
          {(m.data.capabilities?.length ?? 0) > 2 && (
            <span
              className="text-muted-foreground text-xs"
              title={m.data.capabilities?.slice(2).join(", ")}
            >
              +{(m.data.capabilities?.length ?? 0) - 2}
            </span>
          )}
        </div>
      ),
    },
    {
      id: "origin",
      className: "max-lg:hidden",
      header: t("ai.origin"),
      cell: (m) => (
        <Badge variant={m.overridden ? "warning" : "outline"}>
          {m.overridden ? t("ai.origin_override") : t(`ai.origin_${m.origin}`)}
        </Badge>
      ),
    },
    {
      id: "direct",
      header: t("ai.direct_access"),
      hideable: false,
      cell: (m) => <DirectSwitch model={m} disabled={!admin} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.models_title")}
        description={t("ai.catalog_subtitle")}
        tabs={tabs}
        actions={
          admin && (
            <Button
              variant="outline"
              loading={sync.isPending}
              onClick={() => sync.mutate({ org_id: org.id })}
            >
              <RefreshCw aria-hidden />
              {t("ai.sync_now")}
            </Button>
          )
        }
      />
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} />
      ) : (
        <DataGrid
          id="ai-catalog"
          label={t("ai.tab_catalog")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(m) => m.model}
          loading={list.isPending}
          onOpen={setOpen}
          toolbar={
            <FilterBar
              className="flex-1"
              filters={[
                kindFilter,
                {
                  key: "capability",
                  label: t("ai.capability"),
                  options: CAPABILITIES.map((c) => ({ value: c, label: c })),
                },
                {
                  key: "provider",
                  label: t("ai.provider"),
                  options: (providers.data?.providers ?? []).map((p) => ({
                    value: p.id,
                    label: p.slug,
                  })),
                },
              ]}
            >
              <Input
                type="search"
                aria-label={t("ai.search_models")}
                placeholder={t("ai.search_models")}
                className="max-w-xs"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={filtered ? "no-results" : "first-run"}
              title={filtered ? t("ai.none_match") : t("ai.catalog_none")}
              description={filtered ? undefined : t("ai.catalog_none_body")}
            />
          }
          footer={
            list.hasNextPage ? (
              <Button
                variant="outline"
                size="sm"
                loading={list.isFetchingNextPage}
                onClick={() => list.fetchNextPage()}
              >
                {t("ai.load_more")}
              </Button>
            ) : undefined
          }
        />
      )}
      {open && <ModelSheet key={open.model} model={open} onClose={() => setOpen(null)} />}
    </Page>
  );
}

function DirectSwitch({ model: m, disabled }: { model: CatalogModel; disabled: boolean }) {
  const { env } = Route.useRouteContext();
  const set = useOpMutation("ai_direct_models.set", { onError: (e) => toast.error(e) });
  const checked = set.isPending ? !!set.variables?.enabled : m.direct_access;
  return (
    <Switch
      aria-label={t("ai.direct_access_for", { model: m.model })}
      checked={checked}
      disabled={disabled || set.isPending}
      onCheckedChange={(enabled) =>
        set.mutate({
          env_id: env.id,
          provider_id: m.provider_id,
          upstream_model: m.upstream_model,
          enabled,
        })
      }
    />
  );
}

const PRICE_FIELDS = [
  "price_input",
  "price_output",
  "price_cache_read",
  "price_request",
  "price_image",
  "price_search_unit",
] as const;

function ModelSheet({ model: m, onClose }: { model: CatalogModel; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const admin = can(project, "ai:admin");
  const [override, setOverride] = useState("");
  const [abort, setAbort] = useState<"cancel" | "drain" | "when">(m.on_client_abort ?? "cancel");
  // the catalog only labels a KEX policy "when"; its source comes from the direct model row
  // shortcut: reads the first 200 direct models of this provider, page if a provider ever has more
  const stored = useOpQuery<{
    models: { upstream_model: string; on_client_abort: AbortPolicy | null }[];
  }>(
    "ai_direct_models.list",
    { env_id: env.id, provider_id: m.provider_id, limit: 200 },
    { enabled: m.on_client_abort === "when" },
  );
  const storedPolicy = stored.data?.models.find(
    (x) => x.upstream_model === m.upstream_model,
  )?.on_client_abort;
  const [typedWhen, setWhen] = useState<string | null>(null);
  const when =
    typedWhen ?? (typeof storedPolicy === "object" && storedPolicy ? storedPolicy.when : "");
  const o = parseJson(override);
  const save = useOpMutation("ai_catalog.override", {
    onSuccess: () => {
      toast.success(t("ai.override_saved", { model: m.model }));
      onClose();
    },
  });
  const reset = useOpMutation("ai_catalog.override", {
    onSuccess: () => {
      toast.success(t("ai.override_reset", { model: m.model }));
      onClose();
    },
  });
  const direct = useOpMutation("ai_direct_models.set", {
    onSuccess: () => toast.success(t("ai.abort_saved")),
  });
  const d = m.data;

  return (
    <SheetForm
      open
      wide
      onOpenChange={(v) => !v && onClose()}
      title={d.name ?? m.upstream_model}
      description={<span className="font-mono">{m.model}</span>}
      submitLabel={t("ai.save_override")}
      disabled={!admin || !o.ok || override.trim() === ""}
      pending={save.isPending}
      error={save.error ?? reset.error}
      onSubmit={
        admin
          ? () =>
              save.mutate({
                project_id: project.id,
                provider_id: m.provider_id,
                upstream_model: m.upstream_model,
                data: o.ok ? (o.value as Record<string, unknown>) : {},
              })
          : undefined
      }
      extra={
        admin &&
        m.overridden && (
          <Button
            type="button"
            variant="destructive-outline"
            loading={reset.isPending}
            onClick={() =>
              reset.mutate({
                project_id: project.id,
                provider_id: m.provider_id,
                upstream_model: m.upstream_model,
                reset: true,
              })
            }
          >
            {t("ai.reset_override")}
          </Button>
        )
      }
    >
      <FieldGroup title={t("ai.details")}>
        <Facts
          items={[
            [t("ai.provider"), m.provider_slug],
            [t("ai.kind"), t(`ai.kind_${d.kind ?? "chat"}`)],
            [t("ai.context"), d.context_window ? formatNumber(d.context_window) : null],
            [t("ai.max_output"), d.max_output ? formatNumber(d.max_output) : null],
            ...PRICE_FIELDS.filter((k) => d[k] != null).map((k): [string, string] => [
              t(`ai.${k}`),
              k === "price_input" || k === "price_output" || k === "price_cache_read"
                ? `${perMtok(d[k])} ${t("ai.per_mtok")}`
                : `$${((d[k] as number) / 1e6).toFixed(4)}`,
            ]),
            [t("ai.tokenizer"), d.tokenizer ?? null],
            [t("ai.effort_levels"), d.effort_levels?.length ? d.effort_levels.join(", ") : null],
            [
              t("ai.capabilities"),
              d.capabilities?.length ? (
                <span key="caps" className="flex flex-wrap gap-1">
                  {d.capabilities.map((c) => (
                    <Badge key={c} variant="secondary" className="font-mono">
                      {c}
                    </Badge>
                  ))}
                </span>
              ) : null,
            ],
            [t("ai.origin"), m.overridden ? t("ai.origin_override") : t(`ai.origin_${m.origin}`)],
          ]}
        />
      </FieldGroup>

      <FieldGroup title={t("ai.client_abort")} description={t("ai.direct_abort_body")}>
        <SelectField
          label={t("ai.on_client_abort")}
          value={abort}
          options={[
            ["cancel", t("ai.abort_cancel")],
            ["drain", t("ai.abort_drain")],
            ["when", t("ai.abort_when")],
          ]}
          onChange={setAbort}
          disabled={!admin || !m.direct_access}
          hint={m.direct_access ? undefined : t("ai.abort_needs_direct")}
        />
        {abort === "when" && (
          <KexField
            label={t("ai.abort_when_expr")}
            value={when}
            onChange={setWhen}
            error={direct.error}
            hint={t("ai.abort_when_hint")}
          />
        )}
        {admin && m.direct_access && (
          <div className="flex items-center gap-3">
            <Button
              type="button"
              variant="outline"
              size="sm"
              disabled={abort === "when" && when.trim() === ""}
              loading={direct.isPending}
              onClick={() =>
                direct.mutate({
                  env_id: env.id,
                  provider_id: m.provider_id,
                  upstream_model: m.upstream_model,
                  enabled: m.direct_access,
                  on_client_abort: abort === "when" ? { when: when.trim() } : abort,
                })
              }
            >
              {t("ai.save_abort", { env: env.name })}
            </Button>
            {direct.error && !when && <SaveError error={direct.error} />}
          </div>
        )}
      </FieldGroup>

      {admin && (
        <FieldGroup title={t("ai.override")} description={t("ai.override_body")}>
          <JsonField
            label={t("ai.override_fields")}
            value={override}
            onChange={setOverride}
            rows={7}
            hint={t("ai.override_hint")}
          />
        </FieldGroup>
      )}
    </SheetForm>
  );
}
