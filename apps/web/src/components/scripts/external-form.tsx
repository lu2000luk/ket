// The form of an external script's one file, `ket.external.json` (12 §5.1, #233): the integration that runs it and the
// address there, and the hooks it gets. Only hooks another tool may handle are offered; the mode follows from them.
// Settings the form does not show (priority, sample, a node's own fields) stay as they are in the file.
import { Plus, RefreshCw, Trash2, Webhook } from "lucide-react";
import { lazy, Suspense, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { EmptyState, QueryError } from "@/components/states";
import { type ActionList, ActionMenu, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker, type PickerOption } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import { useOpQuery } from "@/lib/api";
import { describeSchedule, parseCron } from "@/lib/backups";
import { type MessageKey, t } from "@/lib/i18n";
import {
  type ExternalHook,
  type ExternalManifest,
  externalUrl,
  type HookFamily,
  type Out,
  parseExternal,
  serializeExternal,
} from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { ChoiceField, useScope } from "./parts";

// the integration forms are a big chunk that only "New integration" needs
const AddIntegration = lazy(() =>
  import("../settings/integrations").then((m) => ({ default: m.AddIntegration })),
);

/** The installs this environment sees that can run scripts; `one(name)` is what a script naming it resolves to. */
export function useScriptSources(enabled = true) {
  const { org, project, env } = useScope();
  const q = useOpQuery<Out<"integrations.list">>(
    "integrations.list",
    { org_id: org.id, project_id: project.id, env_id: env.id, limit: 200 },
    { enabled },
  );
  const list = q.data?.integrations?.filter(
    (i) => i.provides?.includes("script_source") && !i.overridden_by,
  );
  return { list, one: (name?: string) => list?.find((i) => i.name === name), refetch: q.refetch };
}

let zoneList: string[] | undefined;
function zones(): PickerOption[] {
  zoneList ??= ["UTC", ...Intl.supportedValuesOf("timeZone").filter((z) => z !== "UTC")];
  return zoneList.map((z) => ({ value: z, label: z }));
}

/** The catalog family another tool registers under `id`, and the key after it. */
function split(id: string, families: HookFamily[]) {
  const family = families.find((f) => id === f.external_id || id.startsWith(`${f.external_id}:`));
  return { family, key: family ? id.slice((family.external_id ?? "").length + 1) : "" };
}

/** `h` as a hook of family `f`: what only another family's hook has is dropped, what `f` needs starts filled in. */
function toFamily(h: ExternalHook, f: HookFamily, key: string): ExternalHook {
  const { cron, timezone, catch_up, node, durable, ...rest } = h;
  return {
    ...rest,
    id: f.keyed ? `${f.external_id}:${key}` : (f.external_id ?? ""),
    ...(durable && f.external_id === f.background_id ? { durable } : {}),
    ...(f.id === "schedules.cron"
      ? { cron: cron ?? "0 9 * * *", ...(timezone ? { timezone } : {}), catch_up }
      : {}),
    ...(f.id === "journeys.node" ? { node: node ?? { name: "", outputs: ["next"] } } : {}),
  };
}

export function ExternalForm({
  value,
  onChange,
  readOnly,
  onOpenJson,
}: {
  value: string;
  onChange: (text: string) => void;
  readOnly: boolean;
  onOpenJson: () => void;
}) {
  const { project } = useScope();
  const m = parseExternal(value);
  const catalog = useOpQuery<Out<"scripts.hooks_catalog">>(
    "scripts.hooks_catalog",
    { project_id: project.id },
    { staleTime: Number.POSITIVE_INFINITY },
  );
  if (!m)
    return (
      <EmptyState
        variant="error"
        level={2}
        title={t("ext.bad_shape")}
        action={
          <Button size="sm" variant="outline" onClick={onOpenJson}>
            {t("ext.open_json")}
          </Button>
        }
      />
    );

  // no hook can be shown or picked without the catalog
  const failed = !catalog.data && catalog.isError;
  const families = (catalog.data?.hooks ?? []).filter((f) => f.external_id);
  const set = (next: ExternalManifest) => onChange(serializeExternal(next));
  const setHooks = (hooks: ExternalHook[]) => {
    const mode = hooks.map((h) => split(h.id, families).family?.external_mode).find(Boolean);
    set({ ...m, hooks, external: mode ? { ...m.external, mode } : m.external });
  };

  return (
    <div className="flex h-full min-w-0 flex-col gap-8 overflow-auto p-4">
      {/* a fieldset turns every control off at once for a member who may only read */}
      <fieldset disabled={readOnly} className="flex min-w-0 flex-col gap-8">
        <Destination m={m} set={set} />
        {!failed && (
          <section aria-label={t("ext.hooks")} className="flex min-w-0 flex-col gap-3">
            <div className="flex h-7 items-center justify-between">
              <h2 className="text-section">{t("ext.hooks")}</h2>
              {!readOnly && m.hooks.length > 0 && (
                <Button
                  size="sm"
                  variant="outline"
                  onClick={() => setHooks([...m.hooks, { id: "" }])}
                  disabled={m.hooks.some((h) => !h.id)}
                >
                  <Plus aria-hidden />
                  {t("ext.add_hook")}
                </Button>
              )}
            </div>
            {!catalog.data ? (
              <Skeleton className="h-20 w-full rounded-lg" />
            ) : m.hooks.length === 0 ? (
              <div className="rounded-lg border border-dashed">
                <EmptyState
                  level={2}
                  icon={<Webhook aria-hidden />}
                  title={t("ext.no_hooks")}
                  action={
                    !readOnly && (
                      <Button size="sm" variant="outline" onClick={() => setHooks([{ id: "" }])}>
                        <Plus aria-hidden />
                        {t("ext.add_hook")}
                      </Button>
                    )
                  }
                />
              </div>
            ) : (
              <ul className="flex flex-col gap-2">
                {m.hooks.map((h, i) => (
                  <HookRow
                    // biome-ignore lint/suspicious/noArrayIndexKey: an id changes as it is typed; the fields are controlled
                    key={i}
                    hook={h}
                    families={families}
                    others={m.hooks.filter((_, x) => x !== i)}
                    readOnly={readOnly}
                    onChange={(next) => setHooks(m.hooks.map((x, n) => (n === i ? next : x)))}
                    onRemove={() => {
                      setHooks(m.hooks.filter((_, x) => x !== i));
                      if (h.id)
                        toast.undo(t("ext.hook_removed", { hook: h.id }), () => onChange(value));
                    }}
                  />
                ))}
              </ul>
            )}
          </section>
        )}
      </fieldset>
      {failed && (
        <QueryError error={catalog.error} retry={() => void catalog.refetch()} className="" />
      )}
    </div>
  );
}

function Destination({ m, set }: { m: ExternalManifest; set: (m: ExternalManifest) => void }) {
  const { org, project, env } = useScope();
  const sources = useScriptSources();
  // null: never opened, so its chunk is not loaded
  const [adding, setAdding] = useState<boolean | null>(null);
  const ext = m.external;
  const put = (change: Partial<ExternalManifest["external"]>) =>
    set({ ...m, external: { ...ext, ...change } });
  const inst = sources.one(ext.integration);
  const kind = inst?.kind ?? "";
  const byUrl = kind === "activepieces" || kind === "workflow";
  const byPath = ["n8n", "node_red", "windmill"].includes(kind);
  const url = inst && externalUrl(kind, (inst.config ?? {}) as Record<string, unknown>, ext);

  const options: PickerOption[] = (sources.list ?? []).map((i) => ({
    value: i.name ?? "",
    label: i.name ?? "",
    icon: kindIcon(i.kind ?? ""),
    hint: i.enabled === false ? t("ext.off") : undefined,
    disabled: i.enabled === false,
  }));
  // a name that is not here (another environment's, a deleted one) stays visible as what the file says
  if (ext.integration && !inst) options.push({ value: ext.integration, label: ext.integration });

  function pick(name: string | null) {
    const next = sources.one(name ?? undefined);
    const { path, url: old, target, ...rest } = ext;
    // the address of the old kind means nothing to another one
    const same = next?.kind === inst?.kind || !inst;
    set({
      ...m,
      external: {
        ...rest,
        integration: name ?? "",
        ...(same ? { path, url: old, target } : {}),
      },
    });
  }

  return (
    <section aria-label={t("ext.tool")} className="flex min-w-0 flex-col gap-4">
      <h2 className="text-section">{t("ext.tool")}</h2>
      <div className="grid min-w-0 gap-4 sm:grid-cols-2">
        <Field>
          <div className="flex h-5 w-full items-center justify-between">
            <FieldLabel>{t("ext.integration")}</FieldLabel>
            {can(project, "integrations:write") && (
              <Button size="xs" variant="ghost" className="-me-2" onClick={() => setAdding(true)}>
                <Plus aria-hidden />
                {t("ext.new_integration")}
              </Button>
            )}
          </div>
          <Picker
            label={t("ext.integration")}
            className="w-full"
            options={options}
            value={ext.integration || null}
            onChange={pick}
            placeholder={t("ext.pick_integration")}
            empty={t("ext.no_integrations")}
          />
          {ext.integration && sources.list && (!inst || inst.enabled === false) && (
            <p role="alert" className="text-meta text-warning-foreground">
              {t("ext.integration_missing", { name: ext.integration, env: env.name })}
            </p>
          )}
        </Field>
        {byUrl ? (
          <Field>
            <FieldLabel className="h-5">{t(`ext.url_${kind}` as MessageKey)}</FieldLabel>
            <Input
              type="url"
              className="font-mono"
              value={ext.url ?? ""}
              placeholder={String((inst?.config as { url?: string } | undefined)?.url ?? "")}
              onChange={(e) => put({ url: e.target.value || undefined, path: undefined })}
            />
          </Field>
        ) : (
          byPath && (
            <Field>
              <FieldLabel className="h-5">{t(`ext.path_${kind}` as MessageKey)}</FieldLabel>
              <Input
                className="font-mono"
                value={ext.path ?? ""}
                placeholder={kind === "windmill" ? "f/ket/orders" : "ket/orders"}
                onChange={(e) => put({ path: e.target.value || undefined, url: undefined })}
              />
            </Field>
          )
        )}
        {kind === "windmill" && (
          <ChoiceField
            label={t("ext.target")}
            value={ext.target ?? "script"}
            onChange={(v) => put({ target: v as "script" })}
            choices={(["script", "flow", "route"] as const).map((v) => ({
              value: v,
              label: t(`ext.target_${v}`),
            }))}
          />
        )}
        <Field>
          <FieldLabel className="h-5">{t("ext.pii")}</FieldLabel>
          <Tabs
            value={ext.pii ?? "masked"}
            onValueChange={(v) => put({ pii: v === "full" ? "full" : "masked" })}
          >
            <TabsList variant="segmented" aria-label={t("ext.pii")}>
              <TabsTab value="masked">{t("ext.pii_masked")}</TabsTab>
              <TabsTab value="full">{t("ext.pii_full")}</TabsTab>
            </TabsList>
          </Tabs>
          {ext.pii === "full" && <FieldDescription>{t("ext.pii_full_note")}</FieldDescription>}
        </Field>
      </div>
      <OptionalFields>
        <OptionalField
          label={t("ext.timeout")}
          set={ext.timeout_ms !== undefined && ext.timeout_ms !== 10_000}
        >
          <Field className="max-w-60">
            <FieldLabel>{t("ext.timeout")}</FieldLabel>
            <Input
              type="number"
              min={100}
              step={100}
              value={ext.timeout_ms ?? ""}
              placeholder="10000"
              onChange={(e) =>
                put({ timeout_ms: e.target.value ? Number(e.target.value) : undefined })
              }
            />
          </Field>
        </OptionalField>
      </OptionalFields>
      {url && (
        <div className="flex min-w-0 items-center gap-2 text-meta text-muted-foreground">
          <span className="shrink-0">{t("ext.url")}</span>
          <CopyValue value={url} className="min-w-0" />
        </div>
      )}
      {adding !== null && (
        <Suspense fallback={null}>
          <AddIntegration
            capability="script_source"
            open={adding}
            onOpenChange={setAdding}
            place={{ orgId: org.id, orgBase: `/${org.slug}/settings/integrations`, project, env }}
            onCreated={(i) => {
              setAdding(false);
              put({ integration: i.name });
              void sources.refetch();
            }}
          />
        </Suspense>
      )}
    </section>
  );
}

function HookRow({
  hook,
  families,
  others,
  readOnly,
  onChange,
  onRemove,
}: {
  hook: ExternalHook;
  families: HookFamily[];
  others: ExternalHook[];
  readOnly: boolean;
  onChange: (h: ExternalHook) => void;
  onRemove: () => void;
}) {
  const { family, key } = split(hook.id, families);
  const mode = others.map((h) => split(h.id, families).family?.external_mode).find(Boolean);
  const taken = new Set(others.map((h) => h.id));
  const options: PickerOption[] = families.map((f) => ({
    value: f.external_id ?? "",
    label: f.external_id ?? "",
    group: f.area,
    hint:
      mode && f.external_mode !== mode
        ? t(mode === "async" ? "ext.reply_excluded" : "ext.async_excluded")
        : f.fires,
    disabled: (!!mode && f.external_mode !== mode) || (!f.keyed && taken.has(f.external_id ?? "")),
  }));
  // an id written by hand that the catalog does not offer: shown as it is, the build says why it is refused
  if (hook.id && !family) options.push({ value: hook.id, label: hook.id });
  const canQueue = !!family && family.external_id === family.background_id;
  const cronBad = !!hook.cron?.trim() && !parseCron(hook.cron);
  const outputs = hook.node?.outputs ?? [];

  const actions: ActionList = [
    hook.id && copyAction("copy-hook", t("ext.copy_hook"), hook.id),
    canQueue &&
      !readOnly && {
        id: "durable",
        label: t(hook.durable ? "ext.not_durable" : "ext.make_durable"),
        icon: <RefreshCw aria-hidden />,
        onSelect: () => onChange({ ...hook, durable: hook.durable ? undefined : true }),
      },
    !readOnly && {
      id: "remove",
      label: t("ext.remove_hook"),
      icon: <Trash2 aria-hidden />,
      destructive: true,
      confirm: "undo",
      onSelect: onRemove,
    },
  ];

  return (
    <li className="transition-[scale,opacity] spring-bouncy starting:scale-98 starting:opacity-0">
      <ContextMenu actions={actions} className="flex flex-col gap-3 rounded-lg border p-3">
        <div className="flex min-w-0 items-start gap-2">
          <div className="flex min-w-0 flex-1 flex-wrap items-center gap-2">
            <Picker
              label={t("hooks.hook")}
              className="min-w-52 flex-1 font-mono text-mono"
              options={options}
              value={family?.external_id ?? (hook.id || null)}
              onChange={(v) => {
                const f = families.find((x) => x.external_id === v);
                if (f) onChange(toFamily(hook, f, key));
              }}
              placeholder={t("ext.pick_hook")}
              empty={t("ext.no_hook_match")}
            />
            {family?.keyed && (
              <Input
                aria-label={t("ext.key")}
                placeholder={t("ext.key")}
                className="min-w-28 flex-1 font-mono [&_input]:text-ellipsis"
                value={key}
                onChange={(e) =>
                  onChange({ ...hook, id: `${family.external_id}:${e.target.value.trimStart()}` })
                }
              />
            )}
            {(canQueue || family?.always_durable) && (
              <Tip label={t("ext.durable_tip")}>
                {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
                <label className="flex h-8 shrink-0 items-center gap-2 px-1 text-body">
                  <Switch
                    checked={!!hook.durable || !!family?.always_durable}
                    disabled={readOnly || !canQueue}
                    onCheckedChange={(v) => onChange({ ...hook, durable: v || undefined })}
                  />
                  {t("ext.durable")}
                </label>
              </Tip>
            )}
          </div>
          <ActionMenu
            actions={actions}
            size="icon-sm"
            className="mt-0.5"
            label={t("ext.hook_actions", { hook: hook.id || t("ext.hooks") })}
          />
        </div>
        {family?.id === "schedules.cron" && (
          <div className="grid min-w-0 gap-3 sm:grid-cols-2">
            <Field>
              <FieldLabel>{t("ext.cron")}</FieldLabel>
              <Input
                className="font-mono"
                value={hook.cron ?? ""}
                aria-invalid={cronBad || undefined}
                onChange={(e) => onChange({ ...hook, cron: e.target.value })}
              />
              {cronBad ? (
                <p role="alert" className="text-destructive-foreground text-meta">
                  {t("ext.cron_bad")}
                </p>
              ) : (
                hook.cron?.trim() && (
                  <FieldDescription>{describeSchedule(hook.cron)}</FieldDescription>
                )
              )}
            </Field>
            <Field>
              <FieldLabel>{t("ext.timezone")}</FieldLabel>
              <Picker
                label={t("ext.timezone")}
                className="w-full"
                options={zones()}
                value={hook.timezone ?? "UTC"}
                onChange={(z) => onChange({ ...hook, timezone: !z || z === "UTC" ? undefined : z })}
              />
            </Field>
          </div>
        )}
        {family?.id === "journeys.node" && (
          <div className="grid min-w-0 gap-3 sm:grid-cols-2">
            <Field>
              <FieldLabel>{t("ext.node_name")}</FieldLabel>
              <Input
                value={hook.node?.name ?? ""}
                onChange={(e) =>
                  onChange({ ...hook, node: { ...hook.node, name: e.target.value } })
                }
              />
            </Field>
            <Field>
              <FieldLabel>{t("ext.outputs")}</FieldLabel>
              <Outputs
                value={outputs}
                onChange={(next) => onChange({ ...hook, node: { ...hook.node, outputs: next } })}
              />
              <FieldDescription>
                {t("ext.outputs_hint", { port: outputs[0] ?? "next" })}
              </FieldDescription>
            </Field>
          </div>
        )}
      </ContextMenu>
    </li>
  );
}

/** A comma-separated list that keeps the text as typed (a trailing comma) while the list follows it. */
function Outputs({ value, onChange }: { value: string[]; onChange: (v: string[]) => void }) {
  const [text, setText] = useState(value.join(", "));
  const list = (s: string) =>
    s
      .split(",")
      .map((x) => x.trim())
      .filter(Boolean);
  const same = list(text).join() === value.join();
  return (
    <Input
      className="font-mono"
      aria-label={t("ext.outputs")}
      value={same ? text : value.join(", ")}
      onChange={(e) => {
        setText(e.target.value);
        onChange(list(e.target.value));
      }}
    />
  );
}
