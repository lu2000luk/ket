// Add or edit one catalog model of a provider (04 §6.1) with ai_catalog.override: provider, upstream id, kind,
// prices, context window and capabilities up front; the rarely set fields (name, max output, cache prices, per
// request price, release date, reasoning effort levels and default, request parameters, any other catalog field as
// JSON) behind "+" chips. Editing merges only the changed
// fields into the project's override (merge: true), so the untouched ones keep following the catalog; "Reset
// override" (row menu, detail sheet) returns it to its source.
import { useState } from "react";
import {
  JsonField,
  ModelTextField,
  SelectField,
  SheetForm,
  TextField,
  useEnvScope,
  useProviders,
} from "@/components/ai/parts";
import { Choice } from "@/components/flags/choice";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Field, FieldLabel } from "@/components/ui/field";
import { Picker } from "@/components/ui/picker";
import {
  CAPABILITIES,
  type CatalogModel,
  DROPPABLE_PARAMS,
  dollarsToMicros,
  EFFORTS,
  FORCED_EFFORTS,
  intOrNull,
  KINDS,
  type Kind,
  microsToDollars,
  parseJson,
} from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

// the fields this form edits; every other key of the row stays as it is (or comes from "Other fields")
const MONEY = [
  "price_input",
  "price_output",
  "price_cache_read",
  "price_cache_write_5m",
  "price_request",
] as const;
const INTS = ["context_window", "max_output"] as const;
const TEXTS = ["name", "release_date"] as const;
type Key = (typeof MONEY)[number] | (typeof INTS)[number] | (typeof TEXTS)[number];
const DATE = /^\d{4}(-\d{2}){0,2}$/;
type Params = {
  max_tokens_param: string | null;
  drop_params: string[] | null;
  force_reasoning_effort: string | null;
};
// 04 §5.3: the levels the model takes (none: the param matrix decides, else any is passed through) and its default
type Efforts = { effort_levels: string[] | null; default_effort: string | null };

/** Dollars typed by a person: blank is null, invalid is undefined, else micro-USD. */
const money = (text: string) => (text.trim() === "" ? null : (dollarsToMicros(text) ?? undefined));

/** The override `data` of the form: every field for a new model; for an edit of `base` only what changed. */
export function modelData(
  base: Record<string, unknown>,
  f: {
    kind: Kind;
    capabilities: string[];
    values: Record<Key, string>;
    params?: Params & Partial<Efforts>;
    other: Record<string, unknown>;
  },
  edit: boolean,
): Record<string, unknown> | null {
  const out: Record<string, unknown> = {};
  const put = (k: string, v: unknown) => {
    if (!edit || JSON.stringify(v ?? null) !== JSON.stringify(base[k] ?? null)) out[k] = v;
  };
  put("kind", f.kind);
  put("capabilities", f.capabilities);
  for (const k of [...MONEY, ...INTS, ...TEXTS]) {
    const text = f.values[k];
    const v = (MONEY as readonly string[]).includes(k)
      ? money(text)
      : (INTS as readonly string[]).includes(k)
        ? intOrNull(text)
        : text.trim() === ""
          ? null
          : text.trim();
    if (v === undefined || (k === "release_date" && typeof v === "string" && !DATE.test(v)))
      return null;
    // a cleared field is null on an edit (clears the synced value), left out on a new model
    if (v !== null || edit) put(k, v);
  }
  // request params (04 §5.3): unset follows the provider; an empty drop list is unset too
  for (const [k, v] of Object.entries(f.params ?? {})) {
    const value = Array.isArray(v) && v.length === 0 ? null : v;
    if (value !== null || edit) put(k, value);
  }
  return { ...out, ...f.other };
}

export function ModelForm({ model, onClose }: { model?: CatalogModel; onClose: () => void }) {
  const { project, env } = useEnvScope();
  const providers = useProviders();
  const edit = !!model;
  const d = model?.data ?? {};
  const [provider, setProvider] = useState<string | null>(model?.provider_id ?? null);
  const [id, setId] = useState(model?.upstream_model ?? "");
  const [kind, setKind] = useState<Kind>((d.kind as Kind | undefined) ?? "chat");
  const [capabilities, setCapabilities] = useState<string[]>(d.capabilities ?? []);
  const [values, setValues] = useState<Record<Key, string>>(() => {
    const num = (k: Key) => (typeof d[k] === "number" ? String(d[k]) : "");
    return {
      price_input: microsToDollars(d.price_input),
      price_output: microsToDollars(d.price_output),
      price_cache_read: microsToDollars(d.price_cache_read),
      price_cache_write_5m: microsToDollars(d.price_cache_write_5m as number | undefined),
      price_request: microsToDollars(d.price_request),
      context_window: num("context_window"),
      max_output: num("max_output"),
      name: d.name ?? "",
      release_date: d.release_date ?? "",
    };
  });
  const [params, setParams] = useState<Params>({
    max_tokens_param: d.max_tokens_param ?? null,
    drop_params: d.drop_params ?? null,
    force_reasoning_effort: d.force_reasoning_effort ?? null,
  });
  const setParam = <K extends keyof Params>(k: K, v: Params[K]) =>
    setParams((x) => ({ ...x, [k]: v }));
  const [efforts, setEfforts] = useState<Efforts>({
    effort_levels: d.effort_levels ?? null,
    default_effort: d.default_effort ?? null,
  });
  const [otherText, setOther] = useState("");
  const other = parseJson(otherText);
  const otherObj =
    other.ok && other.value && typeof other.value === "object" && !Array.isArray(other.value)
      ? (other.value as Record<string, unknown>)
      : null;
  const data = otherObj
    ? modelData(
        d,
        { kind, capabilities, values, params: { ...params, ...efforts }, other: otherObj },
        edit,
      )
    : null;
  const set = (k: Key) => (v: string) => setValues((x) => ({ ...x, [k]: v }));
  const bad = (k: Key) =>
    values[k].trim() !== "" &&
    ((MONEY as readonly string[]).includes(k)
      ? money(values[k]) === undefined
      : (INTS as readonly string[]).includes(k)
        ? intOrNull(values[k]) === undefined
        : k === "release_date" && !DATE.test(values[k].trim()));
  const slug = providers.data?.providers.find((p) => p.id === provider)?.slug;
  // a new model whose id already has an override: saving replaces that override
  const typedId = useDebounced(id.trim(), 300);
  const same = useOpQuery<{ models: CatalogModel[] }>(
    "ai_catalog.list",
    { env_id: env.id, provider_id: provider, q: typedId, limit: 50 },
    { enabled: !edit && !!provider && typedId !== "", retry: false },
  );
  const replaces = same.data?.models.some((m) => m.upstream_model === typedId && m.overridden);
  const save = useOpMutation("ai_catalog.override", {
    onSuccess: () => {
      toast.success(t("ai.model_saved", { model: `${slug ?? ""}/${id.trim()}` }));
      onClose();
    },
  });
  const field = (k: Key, label: string, placeholder?: string) => (
    <TextField
      label={label}
      value={values[k]}
      onChange={set(k)}
      invalid={bad(k)}
      placeholder={placeholder}
      mono={k !== "name"}
    />
  );
  const chip = (k: Key, label: string, placeholder?: string) => (
    <OptionalField label={label} set={values[k] !== ""}>
      {field(k, label, placeholder)}
    </OptionalField>
  );

  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={edit ? t("ai.model_edit") : t("ai.model_add")}
      description={edit ? <span className="font-mono">{model.model}</span> : undefined}
      submitLabel={t("ai.save")}
      disabled={!provider || id.trim() === "" || !data}
      pending={save.isPending}
      error={save.error}
      onSubmit={() =>
        provider &&
        data &&
        save.mutate({
          project_id: project.id,
          provider_id: provider,
          upstream_model: id.trim(),
          data,
          ...(edit ? { merge: true } : {}),
        })
      }
    >
      <div className="grid gap-4 sm:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]">
        <Field>
          <FieldLabel>{t("ai.provider")}</FieldLabel>
          <Choice
            label={t("ai.provider")}
            className="w-full"
            placeholder={t("ai.pick_provider")}
            value={provider}
            options={(providers.data?.providers ?? []).map((p): [string, string] => [p.id, p.slug])}
            onChange={setProvider}
            disabled={edit}
          />
        </Field>
        <ModelTextField
          label={t("ai.model_id")}
          value={id}
          onChange={setId}
          providerId={provider}
          disabled={edit}
          hint={replaces ? t("ai.model_replaces") : undefined}
        />
      </div>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field>
          <FieldLabel>{t("ai.kind")}</FieldLabel>
          <Choice
            label={t("ai.kind")}
            className="w-full"
            value={kind}
            options={KINDS.map((k): [Kind, string] => [k, t(`ai.kind_${k}`)])}
            onChange={setKind}
          />
        </Field>
        {field("context_window", t("ai.context_window"), "128000")}
        {field("price_input", t("ai.price_input_mtok"), "3")}
        {field("price_output", t("ai.price_output_mtok"), "15")}
      </div>
      <Field>
        <FieldLabel>{t("ai.capabilities")}</FieldLabel>
        <Picker
          multiple
          label={t("ai.capabilities")}
          className="w-full"
          options={CAPABILITIES.map((c) => ({ value: c, label: c }))}
          value={capabilities}
          onChange={setCapabilities}
        />
      </Field>
      <OptionalFields>
        {chip("name", t("ai.name"))}
        {chip("max_output", t("ai.max_output"), "16384")}
        {chip("price_cache_read", t("ai.price_cache_read_mtok"), "0.3")}
        {chip("price_cache_write_5m", t("ai.price_cache_write_mtok"), "3.75")}
        {chip("price_request", t("ai.price_request_usd"), "0.001")}
        {chip("release_date", t("ai.release_date"), "2026-01-31")}
        {kind === "chat" && (
          <OptionalField
            label={t("ai.reasoning_effort")}
            set={!!efforts.effort_levels?.length || efforts.default_effort !== null}
          >
            <div className="grid gap-4 sm:grid-cols-2">
              <div className="flex w-full flex-col gap-2">
                <span className="font-medium text-sm">{t("ai.effort_levels")}</span>
                <Picker
                  multiple
                  chips
                  label={t("ai.effort_levels")}
                  placeholder={t("ai.effort_levels_any")}
                  className="w-full"
                  options={EFFORTS.map((e) => ({ value: e, label: e }))}
                  value={efforts.effort_levels ?? []}
                  // kept lowest first, as the server lists them
                  onChange={(v) =>
                    setEfforts((x) => ({
                      ...x,
                      effort_levels: EFFORTS.filter((e) => v.includes(e)),
                    }))
                  }
                />
              </div>
              <SelectField
                label={t("ai.default_effort")}
                value={efforts.default_effort ?? "unknown"}
                options={[
                  ["unknown", t("ai.default_effort_unknown")],
                  ...EFFORTS.map((e): [string, string] => [e, e]),
                ]}
                onChange={(v) =>
                  setEfforts((x) => ({ ...x, default_effort: v === "unknown" ? null : v }))
                }
              />
            </div>
          </OptionalField>
        )}
        {kind === "chat" && (
          <OptionalField
            label={t("ai.request_params")}
            set={Object.values(params).some(
              (v) => v != null && (!Array.isArray(v) || v.length > 0),
            )}
          >
            <div className="grid gap-4 sm:grid-cols-2">
              <SelectField
                label={t("ai.set_max_tokens_param")}
                value={params.max_tokens_param ?? "default"}
                options={[
                  ["default", t("ai.max_tokens_param_default")],
                  ["max_tokens", "max_tokens"],
                  ["max_completion_tokens", "max_completion_tokens"],
                ]}
                onChange={(v) => setParam("max_tokens_param", v === "default" ? null : v)}
              />
              <SelectField
                label={t("ai.set_force_effort")}
                value={params.force_reasoning_effort ?? "default"}
                options={[
                  ["default", t("ai.force_effort_default")],
                  ...FORCED_EFFORTS.map((e): [string, string] => [e, e]),
                ]}
                onChange={(v) => setParam("force_reasoning_effort", v === "default" ? null : v)}
              />
            </div>
            <div className="flex w-full flex-col gap-2">
              <span className="font-medium text-sm">{t("ai.set_drop_params")}</span>
              <Picker
                multiple
                chips
                label={t("ai.set_drop_params")}
                placeholder={t("ai.drop_params_provider")}
                className="w-full"
                options={DROPPABLE_PARAMS.map((p) => ({ value: p, label: p }))}
                value={params.drop_params ?? []}
                onChange={(v) => setParam("drop_params", v)}
              />
            </div>
          </OptionalField>
        )}
        <OptionalField label={t("ai.other_fields")} set={otherText !== ""}>
          <JsonField
            label={t("ai.other_fields")}
            value={otherText}
            onChange={setOther}
            hint={t("ai.override_hint")}
          />
        </OptionalField>
      </OptionalFields>
    </SheetForm>
  );
}
