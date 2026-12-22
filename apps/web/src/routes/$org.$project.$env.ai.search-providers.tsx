// Search providers (04 §25.2, #163): the web search backends of the `web` plugin (Exa, Tavily, Brave, Serper,
// SearXNG) with their write-only key, result cap and price per search; a sheet to add or edit one and a live test.
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Power, Trash2 } from "lucide-react";
import { useState } from "react";
import {
  ConfirmDelete,
  Mono,
  SaveError,
  SelectField,
  SheetForm,
  TextField,
  ToggleRow,
} from "@/components/ai/parts";
import { kindIcon } from "@/components/brand-icons";
import { fmtMicros } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { dollarsToMicros, intOrNull, type SearchProvider } from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/search-providers")({
  component: SearchProvidersPage,
});

const SLUG = /^[a-z0-9][a-z0-9_-]{0,31}$/;

function SearchProvidersPage() {
  const { project } = Route.useRouteContext();
  const q = useOpPages<{ search_providers: SearchProvider[]; next?: string | null }>(
    "ai_search_providers.list",
    {
      project_id: project.id,
      limit: 200,
    },
  );
  const admin = can(project, "ai:admin");
  const [open, setOpen] = useState<SearchProvider | "new" | null>(null);
  const update = useOpMutation("ai_search_providers.update", { onError: (e) => toast.error(e) });
  const remove = useOpMutation("ai_search_providers.delete", { onError: (e) => toast.error(e) });
  const columns: Column<SearchProvider>[] = [
    {
      id: "slug",
      header: t("ai.search_provider"),
      hideable: false,
      title: (s) => s.slug,
      cell: (s) => (
        <div className="flex min-w-0 flex-col">
          <span className="truncate font-medium font-mono text-sm">{s.slug}</span>
          <Mono className="text-muted-foreground">{s.base_url}</Mono>
        </div>
      ),
    },
    {
      id: "kind",
      header: t("ai.engine"),
      cell: (s) => <KindLabel set="search_engine" value={s.kind} />,
    },
    {
      id: "key",
      header: t("ai.key"),
      cell: (s) =>
        s.has_key ? (
          <StatusBadge tone="success" label={t("ai.key_set")} />
        ) : (
          <StatusBadge tone={s.kind === "searxng" ? "neutral" : "warning"} label={t("ai.no_key")} />
        ),
    },
    {
      id: "max",
      header: t("ai.max_results"),
      numeric: true,
      cell: (s) => (s.max_results == null ? "—" : formatNumber(s.max_results)),
    },
    {
      id: "price",
      header: t("ai.price_per_search"),
      numeric: true,
      cell: (s) => fmtMicros(s.price_micros),
    },
    {
      id: "enabled",
      header: t("ai.enabled"),
      hideable: false,
      cell: (s) => <EnableSwitch sp={s} disabled={!admin} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.search_title")}
        actions={
          admin && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("ai.search_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="ai-search-providers"
          label={t("ai.search_title")}
          columns={columns}
          rows={q.isPending ? undefined : q.data.pages.flatMap((p) => p.search_providers ?? [])}
          paging={q}
          rowKey={(s) => s.slug}
          loading={q.isPending}
          onOpen={setOpen}
          rowActions={(s) => [
            admin && {
              id: "toggle",
              label: !s.disabled ? t("palette.turn_off") : t("palette.turn_on"),
              icon: <Power aria-hidden />,
              onSelect: () =>
                update.mutate({ project_id: project.id, slug: s.slug, disabled: !s.disabled }),
            },
            admin && {
              id: "delete",
              label: t("ai.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("ai.search_delete_title", { slug: s.slug }),
                description: t("ai.search_delete_body"),
              },
              onSelect: () =>
                remove
                  .mutateAsync({ project_id: project.id, slug: s.slug })
                  .then(() => void toast.success(t("ai.search_deleted", { slug: s.slug }))),
            },
          ]}
          empty={
            <EmptyState
              firstRun
              title={t("ai.search_none")}
              description={t("ai.search_none_body")}
              action={
                admin && (
                  <Button onClick={() => setOpen("new")}>
                    <Plus aria-hidden />
                    {t("ai.search_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {open !== null && (
        <SearchSheet
          key={open === "new" ? "new" : open.slug}
          sp={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Page>
  );
}

function EnableSwitch({ sp, disabled }: { sp: SearchProvider; disabled: boolean }) {
  const { project } = Route.useRouteContext();
  const update = useOpMutation("ai_search_providers.update", { onError: (e) => toast.error(e) });
  return (
    <Switch
      aria-label={t("ai.enabled_named", { name: sp.slug })}
      checked={update.isPending ? !update.variables?.disabled : !sp.disabled}
      disabled={disabled || update.isPending}
      onCheckedChange={(on) =>
        update.mutate({ project_id: project.id, slug: sp.slug, disabled: !on })
      }
    />
  );
}

const DEFAULT_URL: Record<SearchProvider["kind"], string> = {
  exa: "https://api.exa.ai",
  tavily: "https://api.tavily.com",
  brave: "https://api.search.brave.com",
  serper: "https://google.serper.dev",
  searxng: "http://searxng:8080",
};

function SearchSheet({ sp, onClose }: { sp: SearchProvider | null; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const admin = can(project, "ai:admin");
  const [slug, setSlug] = useState(sp?.slug ?? "");
  const [kind, setKind] = useState<SearchProvider["kind"]>(sp?.kind ?? "exa");
  const [baseUrl, setBaseUrl] = useState(sp?.base_url ?? "");
  const [key, setKey] = useState("");
  const [removeKey, setRemoveKey] = useState(false);
  const [max, setMax] = useState(sp?.max_results?.toString() ?? "");
  const [price, setPrice] = useState(sp ? String(sp.price_micros / 1e6) : "");
  const [del, setDel] = useState(false);
  const maxN = intOrNull(max);
  const priceMicros = price.trim() === "" ? null : dollarsToMicros(price);
  const ok =
    (sp || SLUG.test(slug)) && maxN !== undefined && (price.trim() === "" || priceMicros !== null);
  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation("ai_search_providers.create", {
    onSuccess: () => done(t("ai.search_created", { slug })),
  });
  const update = useOpMutation("ai_search_providers.update", {
    onSuccess: () => done(t("ai.search_saved", { slug })),
  });
  const remove = useOpMutation("ai_search_providers.delete", {
    onSuccess: () => done(t("ai.search_deleted", { slug })),
  });
  const test = useOpMutation<{
    ok: boolean;
    latency_ms: number;
    results: number;
    error: string | null;
  }>("ai_search_providers.test");
  const body = {
    project_id: project.id,
    kind,
    ...(baseUrl.trim() ? { base_url: baseUrl.trim() } : {}),
    ...(key ? { api_key: key } : {}),
    ...(maxN != null ? { max_results: maxN } : {}),
    ...(priceMicros != null ? { price_micros: priceMicros } : {}),
  };
  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={sp ? sp.slug : t("ai.search_new")}
      description={t("ai.search_sheet_body")}
      submitLabel={sp ? t("ai.save") : t("ai.create")}
      disabled={!ok || !admin}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        sp
          ? update.mutate({ ...body, slug: sp.slug, ...(removeKey ? { remove_key: true } : {}) })
          : create.mutate({ ...body, slug })
      }
      extra={
        sp &&
        admin && (
          <>
            <Button
              type="button"
              variant="outline"
              loading={test.isPending}
              onClick={() => test.mutate({ env_id: env.id, slug: sp.slug })}
            >
              {t("ai.test")}
            </Button>
            <Button type="button" variant="destructive-outline" onClick={() => setDel(true)}>
              {t("ai.delete")}
            </Button>
          </>
        )
      }
    >
      <TextField
        label={t("ai.slug")}
        value={slug}
        mono
        autoFocus={!sp}
        disabled={!!sp}
        placeholder="web"
        invalid={!sp && slug !== "" && !SLUG.test(slug)}
        onChange={setSlug}
      />
      <SelectField
        label={t("ai.engine")}
        value={kind}
        options={kindOptions("search_engine").map((o): [SearchProvider["kind"], string] => [
          o.value,
          o.label,
        ])}
        iconOf={kindIcon}
        onChange={setKind}
      />
      <TextField
        label={t("ai.base_url")}
        value={baseUrl}
        mono
        optional
        placeholder={DEFAULT_URL[kind]}
        onChange={setBaseUrl}
        hint={sp ? t("ai.blank_keeps") : undefined}
      />
      <TextField
        label={sp?.has_key ? t("ai.new_key") : t("ai.api_key")}
        value={key}
        type="password"
        mono
        optional
        onChange={setKey}
        hint={kind === "searxng" ? t("ai.searxng_keyless") : t("ai.key_hint")}
      />
      {sp?.has_key && (
        <ToggleRow label={t("ai.remove_key")} checked={removeKey} onChange={setRemoveKey} />
      )}
      <div className="grid gap-4 sm:grid-cols-2">
        <TextField
          label={t("ai.max_results")}
          value={max}
          type="number"
          optional
          placeholder="5"
          onChange={setMax}
          invalid={maxN === undefined}
          hint={sp ? t("ai.blank_keeps") : undefined}
        />
        <TextField
          label={t("ai.price_per_search")}
          value={price}
          optional
          placeholder="0.005"
          onChange={setPrice}
          invalid={price.trim() !== "" && priceMicros === null}
          hint={t("ai.price_per_search_hint")}
        />
      </div>
      {test.data && (
        <p role="status" className="flex items-center gap-2 text-sm">
          <StatusBadge
            tone={test.data.ok ? "success" : "error"}
            label={test.data.ok ? t("ai.test_ok") : t("ai.test_failed")}
          />
          <span className="text-muted-foreground tabular-nums">
            {t("ai.n_results", { n: test.data.results })} · {test.data.latency_ms} ms
            {test.data.error ? ` · ${test.data.error}` : ""}
          </span>
        </p>
      )}
      <SaveError error={test.error} />
      {sp && (
        <ConfirmDelete
          open={del}
          onOpenChange={setDel}
          title={t("ai.search_delete_title", { slug: sp.slug })}
          description={t("ai.search_delete_body")}
          pending={remove.isPending}
          error={remove.error}
          onConfirm={() => remove.mutate({ project_id: project.id, slug: sp.slug })}
        />
      )}
    </SheetForm>
  );
}
