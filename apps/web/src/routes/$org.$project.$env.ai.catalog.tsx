// Model catalog (04 §6.1, §18.2): every model of the environment's providers with kind, context, prices and
// capabilities; filters by kind, capability and provider (URL chips) and search; the per-model direct access
// toggle (ai_direct_models.set), marked "Default" while it follows the project/env default, with "Reset direct
// access to default" in the row menu (set enabled: null); a sheet with the full row and the client-abort action; "Add model" and the row's
// Edit / Reset override (ai_catalog.override), "Add models to provider" (ai_catalog.import from models.dev) and
// "Sync now" (ai_catalog.sync).
import { createFileRoute } from "@tanstack/react-router";
import { Download, Ellipsis, Pencil, Plus, RefreshCw, RotateCcw, Trash2 } from "lucide-react";
import { useState } from "react";
import { kindFilter } from "@/components/ai/alias-sheet";
import { CatalogImport } from "@/components/ai/catalog-import";
import { ModelForm } from "@/components/ai/model-form";
import {
  ConfirmDelete,
  Facts,
  FieldGroup,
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
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Switch } from "@/components/ui/switch";
import { type AbortPolicy, CAPABILITIES, type CatalogModel, perMtok, shortTokens } from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/catalog")({ component: CatalogPage });

type Dialog =
  | { kind: "add" }
  | { kind: "edit"; model: CatalogModel }
  | { kind: "remove"; model: CatalogModel }
  | { kind: "import" };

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
  const [dialog, setDialog] = useState<Dialog | null>(null);
  const admin = can(project, "ai:admin");
  const reset = useOpMutation("ai_catalog.override", {
    onSuccess: (_r, i) =>
      toast.success(t("ai.override_reset", { model: String(i.upstream_model) })),
    onError: (e) => toast.error(e),
  });
  const resetDirect = useOpMutation("ai_direct_models.set", {
    onSuccess: (_r, i) =>
      toast.success(t("ai.direct_reset_done", { model: String(i.upstream_model) })),
    onError: (e) => toast.error(e),
  });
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
      cell: (m) => shortTokens(m.data.context_window),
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
    ...(admin
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("ai.edit")}</span>,
            label: t("ai.edit"),
            hideable: false,
            className: "w-12 text-end",
            cell: (m: CatalogModel) => (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t("ai.actions_for", { model: m.model })}
                    />
                  }
                >
                  <Ellipsis aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem onClick={() => setDialog({ kind: "edit", model: m })}>
                    <Pencil aria-hidden />
                    {t("ai.edit")}
                  </MenuItem>
                  {m.direct_access_source === "explicit" && (
                    <MenuItem
                      onClick={() =>
                        resetDirect.mutate({
                          env_id: env.id,
                          provider_id: m.provider_id,
                          upstream_model: m.upstream_model,
                          enabled: null,
                        })
                      }
                    >
                      <RotateCcw aria-hidden />
                      {t("ai.direct_reset")}
                    </MenuItem>
                  )}
                  {m.origin === "override" ? (
                    // declared only here: resetting deletes the model, so it asks first
                    <MenuItem onClick={() => setDialog({ kind: "remove", model: m })}>
                      <Trash2 aria-hidden />
                      {t("ai.remove")}
                    </MenuItem>
                  ) : (
                    m.overridden && (
                      <MenuItem
                        onClick={() =>
                          reset.mutate({
                            project_id: project.id,
                            provider_id: m.provider_id,
                            upstream_model: m.upstream_model,
                            reset: true,
                          })
                        }
                      >
                        <RotateCcw aria-hidden />
                        {t("ai.reset_override")}
                      </MenuItem>
                    )
                  )}
                </MenuPopup>
              </Menu>
            ),
          },
        ]
      : []),
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.models_title")}
        tabs={tabs}
        actions={
          admin && (
            <>
              <Button
                variant="outline"
                loading={sync.isPending}
                onClick={() => sync.mutate({ org_id: org.id })}
              >
                <RefreshCw aria-hidden />
                {t("ai.sync_now")}
              </Button>
              <Button variant="outline" onClick={() => setDialog({ kind: "import" })}>
                <Download aria-hidden />
                {t("ai.import")}
              </Button>
              <Button onClick={() => setDialog({ kind: "add" })}>
                <Plus aria-hidden />
                {t("ai.model_add")}
              </Button>
            </>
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
              action={
                !filtered &&
                admin && (
                  <Button onClick={() => setDialog({ kind: "add" })}>
                    <Plus aria-hidden />
                    {t("ai.model_add")}
                  </Button>
                )
              }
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
      {open && (
        <ModelSheet
          key={open.model}
          model={open}
          onClose={() => setOpen(null)}
          onEdit={() => {
            setOpen(null);
            setDialog({ kind: "edit", model: open });
          }}
        />
      )}
      {dialog?.kind === "import" && <CatalogImport onClose={() => setDialog(null)} />}
      {dialog?.kind === "remove" && (
        <RemoveModel model={dialog.model} onClose={() => setDialog(null)} />
      )}
      {(dialog?.kind === "add" || dialog?.kind === "edit") && (
        <ModelForm
          key={dialog.kind === "edit" ? dialog.model.model : "add"}
          model={dialog.kind === "edit" ? dialog.model : undefined}
          onClose={() => setDialog(null)}
        />
      )}
    </Page>
  );
}

/** Removes a model declared only by the project's override (its reset deletes the whole row). */
function RemoveModel({
  model: m,
  onClose,
  onDone = onClose,
}: {
  model: CatalogModel;
  onClose: () => void;
  /** after the removal (default onClose) */
  onDone?: () => void;
}) {
  const { project } = Route.useRouteContext();
  const remove = useOpMutation("ai_catalog.override", {
    onSuccess: () => {
      toast.success(t("ai.override_reset", { model: m.model }));
      onDone();
    },
  });
  return (
    <ConfirmDelete
      open
      onOpenChange={(o) => !o && onClose()}
      title={t("ai.model_remove_title", { model: m.model })}
      description={t("ai.model_remove_body")}
      confirmLabel={t("ai.remove")}
      pending={remove.isPending}
      error={remove.error}
      onConfirm={() =>
        remove.mutate({
          project_id: project.id,
          provider_id: m.provider_id,
          upstream_model: m.upstream_model,
          reset: true,
        })
      }
    />
  );
}

function DirectSwitch({ model: m, disabled }: { model: CatalogModel; disabled: boolean }) {
  const { env } = Route.useRouteContext();
  const set = useOpMutation("ai_direct_models.set", { onError: (e) => toast.error(e) });
  const checked = set.isPending ? !!set.variables?.enabled : m.direct_access;
  const byDefault = !set.isPending && m.direct_access_source === "default";
  return (
    <span className="inline-flex items-center gap-2">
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
      {byDefault && (
        <span
          className="text-meta text-muted-foreground"
          title={t("ai.direct_default_title", { state: checked ? t("ai.on") : t("ai.off") })}
        >
          {t("ai.direct_default")}
        </span>
      )}
    </span>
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

function ModelSheet({
  model: m,
  onClose,
  onEdit,
}: {
  model: CatalogModel;
  onClose: () => void;
  onEdit: () => void;
}) {
  const { project, env } = Route.useRouteContext();
  const admin = can(project, "ai:admin");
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
  const [removing, setRemoving] = useState(false);
  const when =
    typedWhen ?? (typeof storedPolicy === "object" && storedPolicy ? storedPolicy.when : "");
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
      submitLabel={t("ai.edit")}
      error={reset.error}
      extra={
        admin && (
          <>
            <Button type="button" variant="outline" onClick={onEdit}>
              <Pencil aria-hidden />
              {t("ai.edit")}
            </Button>
            {m.origin === "override" ? (
              <Button type="button" variant="destructive-outline" onClick={() => setRemoving(true)}>
                {t("ai.remove")}
              </Button>
            ) : (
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
            )}
            {removing && (
              <RemoveModel model={m} onClose={() => setRemoving(false)} onDone={onClose} />
            )}
          </>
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
            [t("ai.release_date"), d.release_date ?? null],
            [t("ai.effort_levels"), d.effort_levels?.length ? d.effort_levels.join(", ") : null],
            ...paramFacts(d),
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
    </SheetForm>
  );
}

/** The model's request-param override rows (04 §5.3), only those it sets. */
function paramFacts(d: CatalogModel["data"]): [string, string][] {
  const rows: [string, string | undefined][] = [
    [t("ai.set_max_tokens_param"), d.max_tokens_param],
    [t("ai.set_drop_params"), d.drop_params?.join(", ")],
    [t("ai.set_force_effort"), d.force_reasoning_effort],
  ];
  return rows.filter((r): r is [string, string] => !!r[1]);
}
