// AI providers (08 §2.5 `/ai/providers`, 04 §4.1, §18.2): the environment's effective provider set (project
// providers plus inherited org ones), health from ai_status.get, a sheet to create (from a preset) or edit one with
// its write-only key, settings toggles, the request parameters (openai: upstream API, max-tokens field, params never
// sent, the self-heal toggles and the corrections it saved, with undo), the connection test and, for custom
// providers, the conversion test panel.

import { createFileRoute, Link } from "@tanstack/react-router";
import { Plus, Power, Trash2 } from "lucide-react";
import { useState } from "react";
import {
  ConfirmDelete,
  Facts,
  FieldGroup,
  JsonField,
  Mono,
  SaveError,
  SelectField,
  TextField,
  ToggleRow,
} from "@/components/ai/parts";
import { kindIcon } from "@/components/brand-icons";
import { type Column, DataGrid } from "@/components/data-grid";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import {
  type ApiType,
  DROPPABLE_PARAMS,
  type ParamCorrection,
  type Provider,
  type ProviderPreset,
  type ProviderSettings,
  type ProviderStatus,
  type ProviderTemplate,
  parseJson,
  pretty,
} from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/providers")({
  component: ProvidersPage,
});

const fmtUptime = (u: number | null) =>
  u == null ? "—" : `${(u * 100).toFixed(u >= 0.999 ? 2 : 1)}%`;

function ProvidersPage() {
  const { org, project, env } = Route.useRouteContext();
  const status = useOpQuery<{ providers: ProviderStatus[] }>("ai_status.get", { env_id: env.id });
  const [open, setOpen] = useState<Provider | "new" | null>(null);
  const [search, setSearch] = useState("");
  const admin = can(project, "ai:admin");
  const health = new Map((status.data?.providers ?? []).map((s) => [s.provider_id, s]));
  const needle = useDebounced(search.trim(), 250);
  const list = useOpPages<{ providers: Provider[]; next: string | null; total?: number | null }>(
    "ai_providers.list",
    {
      org_id: org.id,
      project_id: project.id,
      env_id: env.id,
      limit: 100,
      ...(needle ? { q: needle } : {}),
    },
  );
  const rows = list.data?.pages.flatMap((p) => p.providers) ?? [];
  const at = { org_id: org.id, project_id: project.id };
  const update = useOpMutation("ai_providers.update", { onError: (e) => toast.error(e) });
  const remove = useOpMutation("ai_providers.delete", { onError: (e) => toast.error(e) });

  const columns: Column<Provider>[] = [
    {
      id: "provider",
      header: t("ai.provider"),
      hideable: false,
      title: (p) => p.name,
      cell: (p) => (
        <div className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{p.name}</span>
          <Mono className="text-muted-foreground">{p.slug}</Mono>
        </div>
      ),
    },
    {
      id: "api_type",
      header: t("ai.api_type"),
      cell: (p) => <KindLabel set="ai_api" value={p.api_type} />,
    },
    {
      id: "base_url",
      header: t("ai.base_url"),
      className: "max-w-60",
      title: (p) => p.base_url,
      cell: (p) => <Mono className="text-muted-foreground">{p.base_url}</Mono>,
    },
    {
      id: "owner",
      header: t("ai.owner"),
      cell: (p) => (
        <div className="flex flex-wrap gap-1">
          <Badge variant="secondary">
            {p.owner === "org" ? t("ai.owner_org") : t("ai.owner_project")}
          </Badge>
          {p.overridden_by && <Badge variant="warning">{t("ai.overridden")}</Badge>}
          {p.env_id && <Badge variant="outline">{t("ai.env_only", { env: env.name })}</Badge>}
        </div>
      ),
    },
    {
      id: "key",
      header: t("ai.key"),
      cell: (p) => {
        const v = p.key?.values.find((x) => x.env_id === env.id) ?? p.key?.values[0];
        return v ? (
          <span className="font-mono text-xs" title={formatDateTime(v.updated_at)}>
            {v.fingerprint}
          </span>
        ) : (
          <span className="text-muted-foreground">{t("ai.no_key")}</span>
        );
      },
    },
    {
      id: "health",
      header: t("ai.health"),
      cell: (p) => <Health status={health.get(p.id)} disabled={p.disabled} />,
    },
    {
      id: "enabled",
      header: t("ai.enabled_here", { env: env.name }),
      hideable: false,
      cell: (p) => <EnableSwitch provider={p} disabled={!admin || !!p.overridden_by} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.providers_title")}
        actions={
          admin && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("ai.provider_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} />
      ) : (
        <DataGrid
          id="ai-providers"
          label={t("ai.providers_title")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          paging={list}
          rowKey={(p) => p.id}
          loading={list.isPending}
          onOpen={setOpen}
          rowActions={(p) => [
            admin &&
              !p.overridden_by && {
                id: "toggle",
                label: !p.disabled ? t("palette.turn_off") : t("palette.turn_on"),
                icon: <Power aria-hidden />,
                onSelect: () => update.mutate({ ...at, ...enabling(p, p.disabled, env.id) }),
              },
            admin &&
              p.owner !== "org" && {
                id: "delete",
                label: t("ai.delete"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("ai.provider_delete_title", { name: p.name }),
                  description: t("ai.provider_delete_body"),
                },
                onSelect: () =>
                  remove
                    .mutateAsync({ ...at, id: p.id })
                    .then(() => void toast.success(t("ai.provider_deleted", { name: p.name }))),
              },
          ]}
          toolbar={
            <Input
              type="search"
              aria-label={t("ai.search_providers")}
              placeholder={t("ai.search_providers")}
              className="max-w-sm"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
            />
          }
          empty={
            <EmptyState
              firstRun
              variant={needle ? "no-results" : "first-run"}
              title={needle ? t("ai.none_match") : t("ai.providers_none")}
              description={needle ? undefined : t("ai.providers_none_body")}
              action={
                !needle &&
                admin && (
                  <Button onClick={() => setOpen("new")}>
                    <Plus aria-hidden />
                    {t("ai.provider_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {open !== null && (
        <ProviderSheet
          key={open === "new" ? "new" : open.id}
          provider={open === "new" ? null : open}
          status={open === "new" ? undefined : health.get(open.id)}
          onClose={() => setOpen(null)}
        />
      )}
    </Page>
  );
}

function Health({ status, disabled }: { status?: ProviderStatus; disabled: boolean }) {
  if (disabled) return <StatusBadge status="disabled" label={t("ai.disabled")} />;
  if (!status) return <span className="text-muted-foreground">—</span>;
  if (!status.usable)
    return (
      <StatusBadge
        tone="error"
        label={t("ai.unusable")}
        title={status.unusable_reason ?? undefined}
      />
    );
  return <StatusBadge status={status.status} label={t(`ai.status_${status.status}`)} />;
}

/** An org provider is turned off for this project's env only; a project provider everywhere. */
const enabling = (p: Provider, on: boolean, envId: string) => ({
  id: p.id,
  disabled: !on,
  ...(p.owner === "org" ? { env_id: envId } : {}),
});

function EnableSwitch({ provider: p, disabled }: { provider: Provider; disabled: boolean }) {
  const { org, project, env } = Route.useRouteContext();
  const update = useOpMutation("ai_providers.update", {
    onError: (e) => toast.error(e),
  });
  const pending = update.isPending;
  const checked = pending ? !(update.variables?.disabled as boolean) : !p.disabled;
  return (
    <Switch
      aria-label={t("ai.enable_provider", { name: p.name, env: env.name })}
      checked={checked}
      disabled={disabled || pending}
      onCheckedChange={(on) =>
        update.mutate({ org_id: org.id, project_id: project.id, ...enabling(p, on, env.id) })
      }
    />
  );
}

interface Draft {
  slug: string;
  name: string;
  base_url: string;
  api_type: ApiType;
  auth: "default" | "none";
  script_id: string;
  headers: string;
  settings: ProviderSettings;
  api_key: string;
  remove_key: boolean;
  env_only: boolean;
  preset: string;
}

const draftOf = (p: Provider | null): Draft => ({
  slug: p?.slug ?? "",
  name: p?.name ?? "",
  base_url: p?.base_url ?? "",
  api_type: p?.api_type ?? "openai",
  auth: p?.auth ?? "default",
  script_id: p?.script_id ?? "",
  headers: pretty(p?.headers),
  settings: p?.settings ?? {},
  api_key: "",
  remove_key: false,
  env_only: false,
  preset: "",
});

const SLUG = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const BOOL_SETTINGS = [
  "supports_stream",
  "supports_responses",
  "supports_batch",
  "supports_rerank",
  "supports_video",
  "zdr",
  "no_train",
  "h2_ok",
] as const;
// settings that only an openai-type provider reads (04 §24, §25.6)
const OPENAI_ONLY = new Set(["supports_responses", "supports_rerank", "supports_video"]);

function ProviderSheet({
  provider,
  status,
  onClose,
}: {
  provider: Provider | null;
  status?: ProviderStatus;
  onClose: () => void;
}) {
  const { org, project, env } = Route.useRouteContext();
  const admin = can(project, "ai:admin");
  // an inherited org provider is read-only here; "Override" starts a project provider with its slug
  const [overriding, setOverriding] = useState(false);
  const creating = provider === null || overriding;
  const readOnly = !admin || (!creating && provider?.owner === "org");
  const [d, setD] = useState<Draft>(() => draftOf(provider));
  const set = (patch: Partial<Draft>) => setD((x) => ({ ...x, ...patch }));
  const setSetting = (k: keyof ProviderSettings, v: unknown) =>
    setD((x) => ({ ...x, settings: { ...x.settings, [k]: v } }));
  const [del, setDel] = useState(false);

  const presets = useOpQuery<{ presets: ProviderPreset[] }>(
    "ai_providers.presets",
    { org_id: org.id, project_id: project.id },
    { enabled: creating },
  );
  const templates = useOpQuery<{ templates: ProviderTemplate[] }>(
    "ai_providers.templates",
    { org_id: org.id, project_id: project.id },
    { enabled: creating },
  );
  const preset = presets.data?.presets.find((p) => p.id === d.preset);
  const template = templates.data?.templates.find((x) => x.preset === d.preset);

  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation<Provider>("ai_providers.create", {
    onSuccess: (p) => done(t("ai.provider_created", { name: p.name })),
  });
  const update = useOpMutation<Provider>("ai_providers.update", {
    onSuccess: (p) => done(t("ai.provider_saved", { name: p.name })),
  });
  const remove = useOpMutation("ai_providers.delete", {
    onSuccess: () => done(t("ai.provider_deleted", { name: provider?.name ?? "" })),
  });
  const test = useOpMutation<{
    ok: boolean;
    status: number | null;
    latency_ms: number;
    error: string | null;
  }>("ai_providers.test");

  const headers = parseJson(d.headers);
  const valid =
    headers.ok &&
    (!creating || SLUG.test(d.slug)) &&
    (d.api_type !== "custom" || d.script_id !== "");

  function pickPreset(id: string) {
    const p = presets.data?.presets.find((x) => x.id === id);
    if (!p) return set({ preset: "" });
    set({
      preset: id,
      name: d.name || p.name,
      slug: d.slug || p.id.replace(/[^a-z0-9_-]/g, "-").slice(0, 32),
      base_url: p.base_url,
      api_type: p.api_type,
      auth: p.auth,
      headers: pretty(p.headers),
      settings: p.settings,
    });
  }

  function submit() {
    const common = {
      org_id: org.id,
      project_id: project.id,
      ...(d.name ? { name: d.name } : {}),
      base_url: d.base_url,
      api_type: d.api_type,
      auth: d.auth,
      headers: headers.ok ? (headers.value as Record<string, string>) : {},
      settings: d.settings,
      ...(d.api_type === "custom" ? { script_id: d.script_id } : {}),
    };
    if (creating)
      create.mutate({
        ...common,
        slug: d.slug,
        ...(d.preset ? { preset: d.preset } : {}),
        ...(d.env_only ? { env_id: env.id } : {}),
        ...(d.api_key ? { api_key: d.api_key } : {}),
      });
    else if (provider)
      update.mutate({
        ...common,
        id: provider.id,
        // a project provider's key is per environment: a new value rotates this env's key
        ...(d.api_key ? { api_key: d.api_key, env_id: env.id } : {}),
        ...(d.remove_key ? { remove_key: true } : {}),
      });
  }

  const title = creating
    ? overriding
      ? t("ai.provider_override_title", { slug: d.slug })
      : t("ai.provider_new")
    : (provider?.name ?? "");
  const keyValues = provider?.key?.values ?? [];
  const nameOf = (id: string | null) =>
    id ? (project.environments.find((e) => e.id === id)?.name ?? id) : t("ai.all_envs");

  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" style={{ "--sheet-w": "40rem" } as React.CSSProperties}>
        <form
          className="flex min-h-0 flex-1 flex-col"
          onSubmit={(e) => {
            e.preventDefault();
            if (valid && !readOnly) submit();
          }}
        >
          <SheetHeader>
            <SheetTitle>{title}</SheetTitle>
            <SheetDescription>
              {creating ? (
                t("ai.provider_new_body")
              ) : (
                <span className="font-mono">{provider?.slug}</span>
              )}
            </SheetDescription>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-8">
            {!creating && provider?.owner === "org" && (
              <Alert variant="info">
                <AlertTitle>{t("ai.org_provider")}</AlertTitle>
                <AlertDescription>
                  <p>{t("ai.org_provider_body")}</p>
                  {admin && !provider.overridden_by && (
                    <Button
                      size="sm"
                      variant="outline"
                      className="mt-2"
                      onClick={() => {
                        setOverriding(true);
                        set({ api_key: "" });
                      }}
                    >
                      {t("ai.override_here")}
                    </Button>
                  )}
                </AlertDescription>
              </Alert>
            )}

            {creating && !overriding && (
              <FieldGroup title={t("ai.start_from")} description={t("ai.start_from_body")}>
                <SelectField
                  label={t("ai.preset")}
                  value={d.preset || "blank"}
                  options={[
                    ["blank", t("ai.preset_blank")],
                    ...(presets.data?.presets ?? []).map((p): [string, string] => [p.id, p.name]),
                  ]}
                  onChange={(v) => pickPreset(v === "blank" ? "" : v)}
                  iconOf={kindIcon}
                  hint={preset?.note}
                />
                {template && (
                  <Alert variant="warning">
                    <AlertTitle>{t("ai.template_needs", { name: template.name })}</AlertTitle>
                    <AlertDescription>
                      <p>{template.note}</p>
                      <p className="mt-1">
                        {t("ai.template_secrets")}{" "}
                        {template.secrets.map((s) => (
                          <code key={s} className="me-1 rounded-sm bg-muted px-1 font-mono text-xs">
                            {s}
                          </code>
                        ))}
                      </p>
                      <Link
                        to={"../../secrets" as "/"}
                        className="mt-1 inline-block underline underline-offset-2"
                      >
                        {t("ai.set_secrets")}
                      </Link>
                    </AlertDescription>
                  </Alert>
                )}
              </FieldGroup>
            )}

            <FieldGroup title={t("ai.connection")}>
              <div className="grid gap-4 sm:grid-cols-2">
                <TextField
                  label={t("ai.name")}
                  value={d.name}
                  onChange={(name) => set({ name })}
                  optional
                  disabled={readOnly}
                />
                <TextField
                  label={t("ai.slug")}
                  value={d.slug}
                  mono
                  onChange={(slug) => set({ slug })}
                  disabled={!creating || overriding || readOnly}
                  invalid={creating && d.slug !== "" && !SLUG.test(d.slug)}
                  hint={creating ? t("ai.slug_hint") : undefined}
                />
              </div>
              <TextField
                label={t("ai.base_url")}
                value={d.base_url}
                mono
                placeholder="https://api.openai.com/v1"
                onChange={(base_url) => set({ base_url })}
                disabled={readOnly}
              />
              <div className="grid gap-4 sm:grid-cols-2">
                <SelectField
                  label={t("ai.api_type")}
                  value={d.api_type}
                  options={kindOptions("ai_api").map((o): [ApiType, string] => [o.value, o.label])}
                  iconOf={kindIcon}
                  onChange={(api_type) => set({ api_type })}
                  disabled={readOnly}
                  hint={t(`ai.api_${d.api_type}_hint`)}
                />
                <SelectField
                  label={t("ai.auth")}
                  value={d.auth}
                  options={[
                    ["default", t("ai.auth_default")],
                    ["none", t("ai.auth_none")],
                  ]}
                  onChange={(auth) => set({ auth })}
                  disabled={readOnly}
                />
              </div>
              {d.api_type === "custom" && (
                <TextField
                  label={t("ai.script")}
                  value={d.script_id}
                  mono
                  placeholder="scr_… or vertex-convert"
                  onChange={(script_id) => set({ script_id })}
                  disabled={readOnly}
                  hint={t("ai.script_hint")}
                />
              )}
              {creating && !overriding && (
                <ToggleRow
                  label={t("ai.env_only_toggle", { env: env.name })}
                  description={t("ai.env_only_body")}
                  checked={d.env_only}
                  onChange={(env_only) => set({ env_only })}
                />
              )}
            </FieldGroup>

            {!readOnly && (
              <FieldGroup
                title={t("ai.api_key")}
                description={
                  creating ? t("ai.key_write_only") : t("ai.key_rotate", { env: env.name })
                }
              >
                {!creating && keyValues.length > 0 && (
                  <Facts
                    items={keyValues.map((v) => [
                      nameOf(v.env_id),
                      <span key={v.version} className="font-mono text-xs">
                        {v.fingerprint}{" "}
                        <span className="text-muted-foreground">
                          v{v.version} · {formatAgo(v.updated_at)}
                        </span>
                      </span>,
                    ])}
                  />
                )}
                <TextField
                  label={creating ? t("ai.api_key") : t("ai.new_key")}
                  type="password"
                  mono
                  value={d.api_key}
                  onChange={(api_key) => set({ api_key })}
                  optional
                  hint={preset?.keyless ? t("ai.keyless") : t("ai.key_hint")}
                />
                {!creating && provider?.has_key && (
                  <ToggleRow
                    label={t("ai.remove_key")}
                    description={t("ai.remove_key_body")}
                    checked={d.remove_key}
                    onChange={(remove_key) => set({ remove_key })}
                  />
                )}
              </FieldGroup>
            )}

            <FieldGroup title={t("ai.capabilities")} description={t("ai.capabilities_body")}>
              <div className="flex flex-col gap-3">
                {BOOL_SETTINGS.filter((k) => !OPENAI_ONLY.has(k) || d.api_type === "openai").map(
                  (k) => (
                    <ToggleRow
                      key={k}
                      label={t(`ai.set_${k}`)}
                      description={t(`ai.set_${k}_hint`)}
                      checked={!!d.settings[k]}
                      onChange={(v) => setSetting(k, v)}
                      disabled={readOnly}
                    />
                  ),
                )}
              </div>
              {d.api_type === "openrouter" && (
                <SelectField
                  label={t("ai.set_image_route")}
                  value={d.settings.image_route ?? "images"}
                  options={[
                    ["images", t("ai.image_route_images")],
                    ["chat", t("ai.image_route_chat")],
                  ]}
                  onChange={(v) => setSetting("image_route", v)}
                  disabled={readOnly}
                />
              )}
              <div className="grid gap-4 sm:grid-cols-2">
                <TextField
                  label={t("ai.set_api_version")}
                  value={d.settings.api_version ?? ""}
                  mono
                  optional
                  onChange={(v) => setSetting("api_version", v || undefined)}
                  disabled={readOnly}
                />
                <TextField
                  label={t("ai.set_region")}
                  value={d.settings.region ?? ""}
                  mono
                  optional
                  onChange={(v) => setSetting("region", v || undefined)}
                  disabled={readOnly}
                />
                <TextField
                  label={t("ai.set_probe_path")}
                  value={d.settings.probe_path ?? ""}
                  mono
                  optional
                  placeholder="/models"
                  onChange={(v) => setSetting("probe_path", v || undefined)}
                  disabled={readOnly}
                />
                <TextField
                  label={t("ai.set_stream_batch_ms")}
                  value={d.settings.stream_batch_ms?.toString() ?? ""}
                  type="number"
                  optional
                  onChange={(v) => setSetting("stream_batch_ms", v === "" ? undefined : Number(v))}
                  disabled={readOnly}
                />
              </div>
              <JsonField
                label={t("ai.headers")}
                value={d.headers}
                onChange={(headers) => set({ headers })}
                hint={t("ai.headers_hint")}
                rows={3}
              />
            </FieldGroup>

            {(d.api_type === "openai" || d.api_type === "openrouter") && (
              <RequestParams
                openai={d.api_type === "openai"}
                settings={d.settings}
                setSetting={setSetting}
                readOnly={readOnly}
                provider={creating ? null : provider}
              />
            )}

            {!creating && status && (
              <FieldGroup title={t("ai.health")} description={t("ai.health_body")}>
                <TargetHealth status={status} />
              </FieldGroup>
            )}

            {!creating && provider?.api_type === "custom" && admin && (
              <FieldGroup title={t("ai.simulate")} description={t("ai.simulate_body")}>
                <SimulatePanel provider={provider} />
              </FieldGroup>
            )}

            {test.data && (
              <p role="status" className="text-sm">
                <StatusBadge
                  tone={test.data.ok ? "success" : "error"}
                  label={test.data.ok ? t("ai.test_ok") : t("ai.test_failed")}
                />{" "}
                <span className="text-muted-foreground tabular-nums">
                  {test.data.status ?? "—"} · {test.data.latency_ms} ms
                  {test.data.error ? ` · ${test.data.error}` : ""}
                </span>
              </p>
            )}
            <SaveError error={create.error ?? update.error ?? test.error} />
          </SheetBody>
          <SheetFooter>
            {!creating && provider && admin && (
              <div className="me-auto flex items-center gap-2">
                <Button
                  type="button"
                  variant="outline"
                  loading={test.isPending}
                  onClick={() =>
                    test.mutate({
                      org_id: org.id,
                      project_id: project.id,
                      env_id: env.id,
                      id: provider.id,
                    })
                  }
                >
                  {t("ai.test")}
                </Button>
                {provider.owner === "project" && (
                  <Button type="button" variant="destructive-outline" onClick={() => setDel(true)}>
                    {t("ai.delete")}
                  </Button>
                )}
              </div>
            )}
            <Button type="button" variant="ghost" onClick={onClose}>
              {readOnly ? t("ai.close") : t("common.cancel")}
            </Button>
            {!readOnly && (
              <Button
                type="submit"
                disabled={!valid}
                loading={create.isPending || update.isPending}
              >
                {creating ? t("ai.create") : t("ai.save")}
              </Button>
            )}
          </SheetFooter>
        </form>
        {provider && (
          <ConfirmDelete
            open={del}
            onOpenChange={setDel}
            title={t("ai.provider_delete_title", { name: provider.name })}
            description={t("ai.provider_delete_body")}
            pending={remove.isPending}
            error={remove.error}
            onConfirm={() =>
              remove.mutate({ org_id: org.id, project_id: project.id, id: provider.id })
            }
          />
        )}
      </SheetPopup>
    </Sheet>
  );
}

// 04 §5.3: the upstream API, the max-tokens field, params never sent, the self-heal toggles and what it saved
function RequestParams({
  openai,
  settings: s,
  setSetting,
  readOnly,
  provider,
}: {
  // openrouter shares the shaping, not the upstream API choice or the self-heal
  openai: boolean;
  settings: ProviderSettings;
  setSetting: (k: keyof ProviderSettings, v: unknown) => void;
  readOnly: boolean;
  provider: Provider | null;
}) {
  const heal = s.auto_correct_params !== false;
  return (
    <FieldGroup title={t("ai.request_params")}>
      <div className="grid gap-4 sm:grid-cols-2">
        {openai && (
          <SelectField
            label={t("ai.set_upstream_api")}
            value={s.upstream_api ?? "auto"}
            options={[
              ["auto", t("ai.upstream_api_auto")],
              ["chat", t("ai.upstream_api_chat")],
              ["responses", t("ai.upstream_api_responses")],
            ]}
            hint={t("ai.upstream_api_hint")}
            onChange={(v) => setSetting("upstream_api", v === "auto" ? undefined : v)}
            disabled={readOnly}
          />
        )}
        <SelectField
          label={t("ai.set_max_tokens_param")}
          value={s.max_tokens_param ?? "auto"}
          options={[
            ["auto", t("ai.max_tokens_param_auto")],
            ["max_tokens", "max_tokens"],
            ["max_completion_tokens", "max_completion_tokens"],
          ]}
          hint={t("ai.max_tokens_param_hint")}
          onChange={(v) => setSetting("max_tokens_param", v === "auto" ? undefined : v)}
          disabled={readOnly}
        />
      </div>
      <div className="flex w-full flex-col gap-2">
        <span className="font-medium text-sm">{t("ai.set_drop_params")}</span>
        <Picker
          multiple
          chips
          label={t("ai.set_drop_params")}
          placeholder={t("ai.drop_params_none")}
          className="w-full"
          options={DROPPABLE_PARAMS.map((p) => ({ value: p, label: p }))}
          value={s.drop_params ?? []}
          onChange={(v) => setSetting("drop_params", v.length ? v : undefined)}
          disabled={readOnly}
        />
      </div>
      {openai && (
        <>
          <ToggleRow
            label={t("ai.set_auto_correct")}
            checked={heal}
            onChange={(v) => setSetting("auto_correct_params", v ? undefined : false)}
            disabled={readOnly}
          />
          <ToggleRow
            label={t("ai.set_save_corrections")}
            description={t("ai.set_save_corrections_hint")}
            checked={heal && s.save_auto_corrections !== false}
            onChange={(v) => setSetting("save_auto_corrections", v ? undefined : false)}
            disabled={readOnly || !heal}
          />
          {provider && <Corrections provider={provider} readOnly={readOnly} />}
        </>
      )}
    </FieldGroup>
  );
}

/** A saved correction in words: "Sends max_completion_tokens · Drops temperature". */
function correctionSummary(c: ParamCorrection): string {
  return [
    c.max_tokens_param && t("ai.correction_max", { field: c.max_tokens_param }),
    c.drop_params?.length && t("ai.correction_drop", { params: c.drop_params.join(", ") }),
    c.force_reasoning_effort && t("ai.correction_effort", { value: c.force_reasoning_effort }),
  ]
    .filter(Boolean)
    .join(" · ");
}

function Corrections({ provider, readOnly }: { provider: Provider; readOnly: boolean }) {
  const { org, project } = Route.useRouteContext();
  // the sheet keeps the provider it opened with: the undo answer carries the fresh list
  const [all, setAll] = useState(provider.param_corrections ?? {});
  const undo = useOpMutation<Provider>("ai_providers.undo_correction", {
    onSuccess: (p, input) => {
      setAll(p.param_corrections ?? {});
      toast.success(t("ai.correction_undone", { model: String(input.upstream_model) }));
    },
    onError: (e) => toast.error(e),
  });
  const rows = Object.entries(all).sort(([, a], [, b]) => (b.at ?? "").localeCompare(a.at ?? ""));
  if (!rows.length) return null;
  // an inherited org provider (read-only here) is only changed at org scope
  const admin = !readOnly && can(project, "ai:admin");
  return (
    <div className="flex flex-col gap-2">
      <span className="font-medium text-sm">{t("ai.auto_corrections")}</span>
      <ul className="flex flex-col divide-y rounded-lg border">
        {rows.map(([model, c]) => (
          <li key={model} className="flex min-h-10 items-center gap-3 px-3 py-1.5">
            <div className="flex min-w-0 flex-1 flex-col">
              <Mono>{model}</Mono>
              <span className="text-meta text-muted-foreground">{correctionSummary(c)}</span>
              {c.warning && (
                <span className="break-words text-meta text-muted-foreground">{c.warning}</span>
              )}
            </div>
            {c.at && (
              <span
                className="shrink-0 text-meta text-muted-foreground tabular-nums"
                title={formatDateTime(c.at)}
              >
                {formatAgo(c.at)}
              </span>
            )}
            {admin && (
              <Button
                type="button"
                size="sm"
                variant="ghost"
                aria-label={t("ai.correction_undo_label", { model })}
                loading={undo.isPending && undo.variables?.upstream_model === model}
                onClick={() =>
                  undo.mutate({
                    org_id: org.id,
                    project_id: project.id,
                    id: provider.id,
                    upstream_model: model,
                  })
                }
              >
                {t("ai.correction_undo")}
              </Button>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}

function TargetHealth({ status }: { status: ProviderStatus }) {
  if (status.targets.length === 0)
    return <p className="text-muted-foreground text-sm">{t("ai.health_none")}</p>;
  return (
    <div className="overflow-x-auto rounded-xl border">
      <table className="w-full text-sm">
        <thead className="bg-muted/40 text-micro text-muted-foreground">
          <tr className="h-8 text-start">
            <th className="px-3 text-start font-medium">{t("ai.model")}</th>
            <th className="px-3 text-start font-medium">{t("ai.breaker")}</th>
            <th className="px-3 text-end font-medium">{t("ai.uptime_30m")}</th>
            <th className="px-3 text-end font-medium">{t("ai.uptime_30d")}</th>
            <th className="px-3 text-end font-medium">{t("ai.requests_30d")}</th>
          </tr>
        </thead>
        <tbody>
          {status.targets.map((x) => (
            <tr key={x.upstream_model} className="h-9 border-t">
              <td className="max-w-48 px-3">
                <Mono>{x.upstream_model}</Mono>
              </td>
              <td className="px-3">
                <StatusBadge
                  tone={x.state === "closed" ? "success" : x.state === "open" ? "error" : "warning"}
                  label={t(`ai.breaker_${x.state}`)}
                  title={t(`ai.breaker_tip_${x.state}`)}
                />
              </td>
              <td className="px-3 text-end tabular-nums">{fmtUptime(x.uptime_last_30m)}</td>
              <td className="px-3 text-end tabular-nums">{fmtUptime(x.uptime_last_30d)}</td>
              <td className="px-3 text-end tabular-nums">{x.requests_last_30d.toLocaleString()}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

const SAMPLE_BODY = '{\n  "model": "m",\n  "messages": [{ "role": "user", "content": "Hi" }]\n}';
const SAMPLE_UPSTREAM = '{\n  "candidates": [{ "content": { "parts": [{ "text": "Hello" }] } }]\n}';

interface Simulation {
  request: unknown;
  response: unknown;
  verdict: unknown;
  stream: unknown;
  steps: { hook: string | null; status: string; wall_us: number; error: string | null }[];
}

/** The custom provider test panel (04 §4.4, #139): a sample client body and upstream answer through the script. */
function SimulatePanel({ provider }: { provider: Provider }) {
  const { org, project, env } = Route.useRouteContext();
  const [body, setBody] = useState(SAMPLE_BODY);
  const [upstream, setUpstream] = useState(SAMPLE_UPSTREAM);
  const [format, setFormat] = useState<string>("openai.chat");
  const run = useOpMutation<Simulation>("ai_providers.simulate_convert");
  const b = parseJson(body);
  const u = parseJson(upstream);
  return (
    <div className="flex flex-col gap-4">
      <SelectField
        label={t("ai.client_format")}
        value={format}
        options={[
          ["openai.chat", "OpenAI chat"],
          ["openai.responses", "OpenAI responses"],
          ["anthropic.messages", "Anthropic messages"],
          ["gemini.generate", "Gemini generate"],
        ]}
        onChange={setFormat}
      />
      <div className="grid gap-4 sm:grid-cols-2">
        <JsonField label={t("ai.client_body")} value={body} onChange={setBody} optional={false} />
        <JsonField
          label={t("ai.upstream_body")}
          value={upstream}
          onChange={setUpstream}
          optional={false}
        />
      </div>
      <div>
        <Button
          type="button"
          variant="outline"
          disabled={!b.ok || !u.ok}
          loading={run.isPending}
          onClick={() =>
            b.ok &&
            u.ok &&
            run.mutate({
              org_id: org.id,
              project_id: project.id,
              env_id: env.id,
              id: provider.id,
              client_format: format,
              body: b.value as Record<string, unknown>,
              upstream: { status: 200, body: u.value },
            })
          }
        >
          {t("ai.simulate_run")}
        </Button>
      </div>
      <SaveError error={run.error} />
      {run.data && (
        <div className="flex flex-col gap-3">
          <div className="flex flex-wrap gap-2">
            {run.data.steps.map((s, i) => (
              <StatusBadge
                // biome-ignore lint/suspicious/noArrayIndexKey: steps are positional
                key={i}
                status={s.status}
                label={`${s.hook ?? "hook"} · ${s.status} · ${(s.wall_us / 1000).toFixed(1)} ms`}
                title={s.error ?? undefined}
              />
            ))}
          </div>
          {(["request", "response", "verdict"] as const).map((k) => (
            <div key={k} className="flex flex-col gap-1">
              <span className="text-micro text-muted-foreground uppercase">{t(`ai.sim_${k}`)}</span>
              <JsonInspector
                value={run.data?.[k] ?? null}
                label={t(`ai.sim_${k}`)}
                maxHeight="14rem"
              />
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
