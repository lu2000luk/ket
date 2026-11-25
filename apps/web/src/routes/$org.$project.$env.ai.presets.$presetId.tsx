// One request preset (04 §25.1, #162): the template editor (every save is a new version), a render preview through
// ai_presets.render, this environment's labels (promote a version, roll back, remove) and the version history with
// a diff against the latest version.
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  ConfirmDelete,
  Facts,
  JsonField,
  ListField,
  ModelField,
  SaveError,
  SelectField,
  TextField,
  useAiBase,
} from "@/components/ai/parts";
import { Choice } from "@/components/flags/choice";
import { DiffView } from "@/components/flags/diff-view";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { NotFound, PageSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { type Preset, type PresetTemplate, type PresetVersion, parseJson, pretty } from "@/lib/ai";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { parseIds } from "@/lib/flags";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/presets/$presetId")({
  component: PresetPage,
});

function PresetPage() {
  const { presetId } = Route.useParams();
  const { project } = Route.useRouteContext();
  const base = useAiBase();
  const q = useOpQuery<Preset>("ai_presets.get", { project_id: project.id, preset: presetId });
  if (q.isError)
    return q.error instanceof ApiError && q.error.status === 404 ? (
      <NotFound />
    ) : (
      <QueryError error={q.error} retry={() => q.refetch()} />
    );
  if (q.isPending) return <PageSkeleton />;
  const p = q.data;
  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("ai.models_title"), href: `${base}/models` },
          { label: t("ai.tab_presets"), href: `${base}/presets` },
          { label: p.name },
        ]}
        title={<span className="font-mono">{p.name}</span>}
        description={p.description ?? undefined}
        meta={
          <>
            <Badge variant="outline" className="tabular-nums">
              v{p.latest_version}
            </Badge>
            <span>{t("ai.updated_ago", { ago: formatAgo(p.updated_at) })}</span>
            <code className="font-mono">@preset/{p.name}</code>
          </>
        }
      />
      <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_340px]">
        <div className="flex min-w-0 flex-col gap-8">
          <TemplateEditor key={p.latest_version} preset={p} />
          <RenderPreview preset={p} />
        </div>
        <aside className="flex min-w-0 flex-col gap-6">
          <Labels preset={p} />
          <Versions preset={p} />
        </aside>
      </div>
    </Page>
  );
}

function TemplateEditor({ preset: p }: { preset: Preset }) {
  const { project } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const tp = p.template;
  const [model, setModel] = useState(tp.model ?? "");
  const [system, setSystem] = useState(tp.system ?? "");
  const [params, setParams] = useState(pretty(tp.params));
  const [provider, setProvider] = useState(pretty(tp.provider));
  const [plugins, setPlugins] = useState(
    tp.plugins?.length ? JSON.stringify(tp.plugins, null, 2) : "",
  );
  const [transforms, setTransforms] = useState((tp.transforms ?? []).join("\n"));
  const [guardrails, setGuardrails] = useState((tp.guardrails ?? []).join("\n"));
  const [logLevel, setLogLevel] = useState<string>(tp.log_level ?? "inherit");
  const [note, setNote] = useState("");
  const pp = parseJson(params);
  const pv = parseJson(provider);
  const pl = parseJson(plugins.trim() ? plugins : "[]");
  const ok = pp.ok && pv.ok && pl.ok && Array.isArray(pl.ok ? pl.value : null);

  const save = useOpMutation<Preset>("ai_presets.update", {
    onSuccess: (x) => toast.success(t("ai.preset_saved", { version: x.latest_version })),
  });

  function submit() {
    const unset: string[] = [];
    const body: Record<string, unknown> = { project_id: project.id, preset: p.id };
    const put = (k: string, v: unknown, empty: boolean) => {
      if (empty) unset.push(k);
      else body[k] = v;
    };
    put("model", model.trim(), !model.trim());
    put("system", system, !system.trim());
    put("params", pp.ok ? pp.value : {}, !params.trim());
    put("provider", pv.ok ? pv.value : {}, !provider.trim());
    put("plugins", pl.ok ? pl.value : [], !plugins.trim());
    put("transforms", parseIds(transforms), parseIds(transforms).length === 0);
    put("guardrails", parseIds(guardrails), parseIds(guardrails).length === 0);
    put("log_level", logLevel, logLevel === "inherit");
    // only fields the template had can be unset
    const had = new Set(Object.keys(tp));
    const u = unset.filter((k) => had.has(k));
    save.mutate({ ...body, ...(u.length ? { unset: u } : {}), ...(note ? { note } : {}) });
  }

  return (
    <Section title={t("ai.template")} description={t("ai.template_body")} bordered>
      <form
        className="flex flex-col gap-5 p-4"
        onSubmit={(e) => {
          e.preventDefault();
          if (ok && canWrite) submit();
        }}
      >
        <ModelField
          label={t("ai.model")}
          value={model}
          onChange={setModel}
          optional
          hint={t("ai.preset_model_hint")}
        />
        <div className="flex w-full flex-col gap-2">
          <label htmlFor="tpl-system" className="font-medium text-sm">
            {t("ai.system_prompt")}{" "}
            <span className="font-normal text-muted-foreground">{t("ai.optional")}</span>
          </label>
          <Textarea
            id="tpl-system"
            rows={6}
            value={system}
            disabled={!canWrite}
            onChange={(e) => setSystem(e.target.value)}
          />
        </div>
        <div className="grid gap-4 md:grid-cols-2">
          <JsonField
            label={t("ai.params")}
            value={params}
            onChange={setParams}
            disabled={!canWrite}
            hint={t("ai.params_hint")}
          />
          <JsonField
            label={t("ai.provider_prefs")}
            value={provider}
            onChange={setProvider}
            disabled={!canWrite}
            hint={t("ai.provider_prefs_hint")}
          />
        </div>
        <JsonField
          label={t("ai.plugins")}
          value={plugins}
          onChange={setPlugins}
          disabled={!canWrite}
          hint={t("ai.plugins_hint")}
          rows={4}
        />
        <div className="grid gap-4 md:grid-cols-3">
          <ListField
            label={t("ai.transforms")}
            value={transforms}
            onChange={setTransforms}
            disabled={!canWrite}
            rows={2}
            placeholder="middle-out"
          />
          <ListField
            label={t("ai.guardrails")}
            value={guardrails}
            onChange={setGuardrails}
            disabled={!canWrite}
            rows={2}
            placeholder="grd_…"
          />
          <SelectField
            label={t("ai.log_level")}
            value={logLevel}
            options={[
              ["inherit", t("ai.log_inherit")],
              ["none", t("ai.log_none")],
              ["metadata", t("ai.log_metadata")],
              ["full", t("ai.log_full")],
            ]}
            onChange={setLogLevel}
            disabled={!canWrite}
          />
        </div>
        {canWrite && (
          <div className="flex flex-wrap items-end gap-3 border-t pt-4">
            <TextField
              label={t("ai.version_note")}
              value={note}
              onChange={setNote}
              optional
              className="max-w-md flex-1"
            />
            <Button type="submit" disabled={!ok} loading={save.isPending} className="ms-auto">
              {t("ai.save_version", { version: p.latest_version + 1 })}
            </Button>
          </div>
        )}
        <SaveError error={save.error} />
      </form>
    </Section>
  );
}

const sampleBody = (name: string) =>
  JSON.stringify(
    { model: `@preset/${name}`, messages: [{ role: "user", content: "Hello" }] },
    null,
    2,
  );

function RenderPreview({ preset: p }: { preset: Preset }) {
  const { env } = Route.useRouteContext();
  const [body, setBody] = useState(() => sampleBody(p.name));
  const b = parseJson(body);
  const render = useOpMutation<{
    body: unknown;
    model: string | null;
    variant: string | null;
    guardrails: string[];
    preset: { version: number; label: string | null };
  }>("ai_presets.render");
  return (
    <Section title={t("ai.render")} description={t("ai.render_body")} bordered>
      <div className="grid gap-4 p-4 md:grid-cols-2">
        <div className="flex flex-col gap-3">
          <JsonField
            label={t("ai.request_body")}
            value={body}
            onChange={setBody}
            rows={8}
            optional={false}
          />
          <div>
            <Button
              type="button"
              variant="outline"
              disabled={!b.ok}
              loading={render.isPending}
              onClick={() =>
                b.ok && render.mutate({ env_id: env.id, body: b.value as Record<string, unknown> })
              }
            >
              {t("ai.render_run")}
            </Button>
          </div>
          <SaveError error={render.error} />
        </div>
        <div className="flex min-w-0 flex-col gap-2">
          <span className="font-medium text-sm">{t("ai.render_result")}</span>
          {render.data ? (
            <>
              <Facts
                items={[
                  [t("ai.model"), render.data.model],
                  [t("ai.variant"), render.data.variant],
                  [
                    t("ai.version"),
                    `v${render.data.preset.version}${render.data.preset.label ? ` (${render.data.preset.label})` : ""}`,
                  ],
                  [t("ai.guardrails"), render.data.guardrails.join(", ") || null],
                ]}
              />
              <pre className="max-h-72 overflow-auto rounded-xl border bg-muted/40 p-3 font-mono text-xs">
                {JSON.stringify(render.data.body, null, 2)}
              </pre>
            </>
          ) : (
            <p className="rounded-xl border border-dashed p-6 text-center text-muted-foreground text-sm">
              {t("ai.render_empty")}
            </p>
          )}
        </div>
      </div>
    </Section>
  );
}

function Labels({ preset: p }: { preset: Preset }) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const labels = p.labels.filter((l) => l.env_id === env.id);
  const versions = Array.from({ length: p.latest_version }, (_, i) => p.latest_version - i);
  const [name, setName] = useState("");
  const [del, setDel] = useState<string | null>(null);
  const set = useOpMutation<{ label: string; version: number; previous_version: number | null }>(
    "ai_presets.set_label",
    {
      onSuccess: (r) =>
        toast.success(t("ai.label_moved", { label: r.label, version: r.version, env: env.name })),
      onError: (e) => toast.error(e),
    },
  );
  const remove = useOpMutation("ai_presets.delete_label", {
    onSuccess: () => {
      toast.success(t("ai.label_removed", { label: del ?? "" }));
      setDel(null);
    },
  });
  const opts = versions.map((v): [string, string] => [String(v), `v${v}`]);
  return (
    <Section
      title={t("ai.labels_in", { env: env.name })}
      description={t("ai.labels_body")}
      bordered
    >
      <ul className="flex flex-col">
        {labels.length === 0 && (
          <li className="px-4 py-4 text-muted-foreground text-sm">{t("ai.labels_none")}</li>
        )}
        {labels.map((l) => (
          <li key={l.label} className="flex h-12 items-center gap-2 border-b px-4 last:border-b-0">
            <span className="min-w-0 flex-1 truncate font-mono text-sm">{l.label}</span>
            <Choice
              label={t("ai.label_version", { label: l.label })}
              className="w-24"
              value={String(l.version)}
              options={opts}
              disabled={!canWrite || set.isPending}
              onChange={(v) =>
                set.mutate({ env_id: env.id, preset: p.id, label: l.label, version: Number(v) })
              }
            />
            {canWrite && (
              <Button size="xs" variant="ghost" onClick={() => setDel(l.label)}>
                {t("ai.remove")}
              </Button>
            )}
          </li>
        ))}
      </ul>
      {canWrite && (
        <form
          className="flex items-center gap-2 border-t p-3"
          onSubmit={(e) => {
            e.preventDefault();
            if (!name.trim()) return;
            set.mutate(
              { env_id: env.id, preset: p.id, label: name.trim(), version: p.latest_version },
              { onSuccess: () => setName("") },
            );
          }}
        >
          <Input
            aria-label={t("ai.label_new")}
            placeholder={t("ai.label_new")}
            className="font-mono"
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
          <Button type="submit" size="sm" variant="outline" disabled={!name.trim()}>
            {t("ai.label_add", { version: p.latest_version })}
          </Button>
        </form>
      )}
      <ConfirmDelete
        open={del !== null}
        onOpenChange={(o) => !o && setDel(null)}
        title={t("ai.label_remove_title", { label: del ?? "" })}
        description={t("ai.label_remove_body")}
        confirmLabel={t("ai.remove")}
        pending={remove.isPending}
        error={remove.error}
        onConfirm={() => del && remove.mutate({ env_id: env.id, preset: p.id, label: del })}
      />
    </Section>
  );
}

const FIELDS: (keyof PresetTemplate)[] = [
  "model",
  "system",
  "params",
  "provider",
  "plugins",
  "transforms",
  "guardrails",
  "log_level",
];

function Versions({ preset: p }: { preset: Preset }) {
  const { project } = Route.useRouteContext();
  const q = useOpQuery<{ versions: PresetVersion[] }>("ai_presets.versions", {
    project_id: project.id,
    preset: p.id,
    limit: 50,
  });
  const [diff, setDiff] = useState<PresetVersion | null>(null);
  const latest =
    q.data?.versions.find((v) => v.version === p.latest_version)?.template ?? p.template;
  const changes = diff
    ? Object.fromEntries(
        FIELDS.filter((f) => JSON.stringify(diff.template[f]) !== JSON.stringify(latest[f])).map(
          (f) => [f, [diff.template[f], latest[f]]],
        ),
      )
    : undefined;
  return (
    <Section title={t("ai.versions")} bordered>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
      ) : (
        <Panel className="max-h-96 overflow-y-auto rounded-none border-0">
          <ul className="flex flex-col">
            {(q.data?.versions ?? []).map((v) => (
              <li
                key={v.version}
                className="flex min-h-12 items-center gap-3 border-b px-4 py-2 last:border-b-0"
              >
                <Badge
                  variant={v.version === p.latest_version ? "info" : "outline"}
                  className="tabular-nums"
                >
                  v{v.version}
                </Badge>
                <div className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate text-sm">{v.note ?? t("ai.no_note")}</span>
                  <span
                    className="text-meta text-muted-foreground"
                    title={formatDateTime(v.inserted_at)}
                  >
                    {formatAgo(v.inserted_at)}
                  </span>
                </div>
                {v.version !== p.latest_version && (
                  <Button size="xs" variant="ghost" onClick={() => setDiff(v)}>
                    {t("ai.diff")}
                  </Button>
                )}
              </li>
            ))}
          </ul>
        </Panel>
      )}
      <Dialog open={diff !== null} onOpenChange={(o) => !o && setDiff(null)}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>
              {t("ai.diff_title", { from: diff?.version ?? 0, to: p.latest_version })}
            </DialogTitle>
            <DialogDescription>{t("ai.diff_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <DiffView
              changes={changes}
              label={t("ai.diff")}
              fromLabel={`v${diff?.version ?? ""}`}
              toLabel={`v${p.latest_version}`}
            />
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </Section>
  );
}
