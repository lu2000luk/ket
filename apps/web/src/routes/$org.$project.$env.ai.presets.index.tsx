// Request presets (04 §25.1, #162): saved request templates a client names as `@preset/<name>[@label]`; the list
// with model, latest version and this environment's labels, and a sheet to create one.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import {
  JsonField,
  ModelField,
  Mono,
  SheetForm,
  TextField,
  useAiBase,
  useHubTabs,
} from "@/components/ai/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { type Preset, parseJson } from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/presets/")({ component: PresetsPage });

const NAME = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

function PresetsPage() {
  const { project, env } = Route.useRouteContext();
  const tabs = useHubTabs("models");
  const base = useAiBase();
  const navigate = useNavigate();
  const [create, setCreate] = useState(false);
  const [search, setSearch] = useState("");
  const needle = useDebounced(search.trim(), 250);
  const q = useOpPages<{ presets: Preset[]; next: string | null; total?: number | null }>(
    "ai_presets.list",
    { project_id: project.id, limit: 100, ...(needle ? { q: needle } : {}) },
  );
  const canWrite = can(project, "ai:write");
  const rows = q.data?.pages.flatMap((p) => p.presets) ?? [];
  const href = (p: Preset) => `${base}/presets/${encodeURIComponent(p.id)}`;

  const columns: Column<Preset>[] = [
    {
      id: "preset",
      header: t("ai.preset"),
      hideable: false,
      title: (p) => p.description ?? p.name,
      cell: (p) => (
        <Link
          to={href(p) as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium font-mono text-sm">{p.name}</span>
          {p.description && (
            <span className="truncate text-muted-foreground text-xs">{p.description}</span>
          )}
        </Link>
      ),
    },
    {
      id: "model",
      header: t("ai.model"),
      className: "max-w-64",
      cell: (p) =>
        p.template.model ? (
          <Mono>{p.template.model}</Mono>
        ) : (
          <span className="text-muted-foreground">{t("ai.model_from_request")}</span>
        ),
    },
    {
      id: "labels",
      header: t("ai.labels_in", { env: env.name }),
      cell: (p) => {
        const ls = p.labels.filter((l) => l.env_id === env.id);
        return ls.length ? (
          <div className="flex flex-wrap gap-1">
            {ls.map((l) => (
              <Badge key={l.label} variant="outline">
                <span className="font-mono">{l.label}</span>
                <span className="text-muted-foreground tabular-nums">v{l.version}</span>
              </Badge>
            ))}
          </div>
        ) : (
          <span className="text-muted-foreground">—</span>
        );
      },
    },
    {
      id: "version",
      header: t("ai.latest_version"),
      numeric: true,
      cell: (p) => `v${p.latest_version}`,
    },
    {
      id: "updated",
      header: t("ai.updated"),
      cell: (p) => (
        <span className="text-muted-foreground text-xs" title={p.updated_at}>
          {formatAgo(p.updated_at)}
        </span>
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
                {t("ai.preset_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="ai-presets"
          label={t("ai.tab_presets")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          paging={q}
          rowKey={(p) => p.id}
          loading={q.isPending}
          onOpen={(p) => void navigate({ href: href(p) })}
          toolbar={
            <Input
              type="search"
              aria-label={t("ai.search_presets")}
              placeholder={t("ai.search_presets")}
              className="max-w-sm"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
            />
          }
          empty={
            <EmptyState
              firstRun
              variant={needle ? "no-results" : "first-run"}
              title={needle ? t("ai.none_match") : t("ai.presets_none")}
              description={needle ? undefined : t("ai.presets_none_body")}
              action={
                !needle &&
                canWrite && (
                  <Button onClick={() => setCreate(true)}>
                    <Plus aria-hidden />
                    {t("ai.preset_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {create && <CreatePreset onClose={() => setCreate(false)} />}
    </Page>
  );
}

function CreatePreset({ onClose }: { onClose: () => void }) {
  const { project } = Route.useRouteContext();
  const base = useAiBase();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [model, setModel] = useState("");
  const [system, setSystem] = useState("");
  const [params, setParams] = useState("");
  const p = parseJson(params);
  const create = useOpMutation<Preset>("ai_presets.create", {
    onSuccess: (x) => {
      toast.success(t("ai.preset_created", { name: x.name }));
      onClose();
      void navigate({ href: `${base}/presets/${encodeURIComponent(x.id)}` });
    },
  });
  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={t("ai.preset_new")}
      description={t("ai.preset_new_body")}
      submitLabel={t("ai.create")}
      disabled={!NAME.test(name) || !p.ok}
      pending={create.isPending}
      error={create.error}
      onSubmit={() =>
        create.mutate({
          project_id: project.id,
          name,
          ...(description ? { description } : {}),
          ...(model ? { model } : {}),
          ...(system ? { system } : {}),
          ...(p.ok && params.trim() ? { params: p.value } : {}),
        })
      }
    >
      <TextField
        label={t("ai.name")}
        value={name}
        mono
        autoFocus
        placeholder="support-bot"
        invalid={name !== "" && !NAME.test(name)}
        hint={t("ai.preset_name_hint", { name: name || "support-bot" })}
        onChange={setName}
      />
      <ModelField
        label={t("ai.model")}
        value={model}
        onChange={setModel}
        optional
        hint={t("ai.preset_model_hint")}
      />
      <div className="flex w-full flex-col gap-2">
        <label htmlFor="preset-system" className="font-medium text-sm">
          {t("ai.system_prompt")}{" "}
          <span className="font-normal text-muted-foreground">{t("ai.optional")}</span>
        </label>
        <Textarea
          id="preset-system"
          rows={5}
          value={system}
          onChange={(e) => setSystem(e.target.value)}
        />
      </div>
      <JsonField
        label={t("ai.params")}
        value={params}
        onChange={setParams}
        hint={t("ai.params_hint")}
      />
      <OptionalFields>
        <OptionalField label={t("ai.description")} set={description !== ""}>
          <TextField label={t("ai.description")} value={description} onChange={setDescription} />
        </OptionalField>
      </OptionalFields>
    </SheetForm>
  );
}
