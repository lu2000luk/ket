// Guardrails (08 §2.5 `/ai/guardrails`, 04 §14, #83, #167): the environment's checks in run order (drag or arrows
// reorder through ai_guardrails.reorder), enable/disable inline, and a sheet with one form per check kind (PII,
// regex deny, token and cost caps, JSON schema, moderation, prompt injection), the stage, action and scope.
import { createFileRoute } from "@tanstack/react-router";
import { GripVertical, Plus } from "lucide-react";
import { useState } from "react";
import {
  ConfirmDelete,
  FieldGroup,
  JsonField,
  ListField,
  ModelField,
  ModelListField,
  ModelTextField,
  MoveButtons,
  SelectField,
  SheetForm,
  TextField,
  ToggleRow,
} from "@/components/ai/parts";
import { HideWhenEmpty, Page, PageHeader, Panel } from "@/components/page";
import { Delayed, EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import {
  CHECK_KINDS,
  type CheckKind,
  dollarsToMicros,
  type Guardrail,
  move,
  parseJson,
  parseLines,
  pretty,
} from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { parseIds } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/guardrails")({
  component: GuardrailsPage,
});

const PRE_ONLY = new Set<CheckKind>([
  "max_input_tokens",
  "max_cost_micros",
  "prompt_injection_heuristic",
]);
const POST_ONLY = new Set<CheckKind>(["json_schema"]);
const REWRITES = new Set<CheckKind>(["pii", "regex_deny"]);

function GuardrailsPage() {
  const { project, env } = Route.useRouteContext();
  const q = useOpAll<{ guardrails: Guardrail[] }>("ai_guardrails.list", {
    env_id: env.id,
    limit: 200,
  });
  const canWrite = can(project, "ai:write");
  const [open, setOpen] = useState<Guardrail | "new" | null>(null);
  const [drag, setDrag] = useState<number | null>(null);
  // kept until the refetch after the save replaces q.data, so the list does not snap back meanwhile
  const [order, setOrder] = useState<{ from: unknown; rows: Guardrail[] } | null>(null);
  const reorder = useOpMutation("ai_guardrails.reorder", {
    onError: (e) => {
      setOrder(null);
      toast.error(e);
    },
  });
  const list = (order?.from === q.data ? order?.rows : undefined) ?? q.data?.guardrails ?? [];
  const commit = (next: Guardrail[]) => {
    if (next === list) return;
    setOrder({ from: q.data, rows: next });
    reorder.mutate({ env_id: env.id, ids: next.map((g) => g.id) });
  };

  return (
    <Page>
      <PageHeader
        title={t("ai.guardrails_title")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("ai.guardrail_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Delayed>
          <ListSkeleton rows={4} />
        </Delayed>
      ) : list.length === 0 ? (
        <Panel>
          <EmptyState
            firstRun
            title={t("ai.guardrails_none")}
            description={t("ai.guardrails_none_body")}
            action={
              canWrite && (
                <Button onClick={() => setOpen("new")}>
                  <Plus aria-hidden />
                  {t("ai.guardrail_new")}
                </Button>
              )
            }
          />
        </Panel>
      ) : (
        <div className="flex flex-col gap-3">
          <p className="text-meta text-muted-foreground">{t("ai.guardrails_order_hint")}</p>
          <Panel>
            <ol aria-label={t("ai.guardrails_title")}>
              {list.map((g, i) => (
                <li
                  key={g.id}
                  draggable={canWrite}
                  onDragStart={() => setDrag(i)}
                  onDragOver={(e) => e.preventDefault()}
                  onDrop={() => {
                    if (drag !== null) commit(move(list, drag, i - drag));
                    setDrag(null);
                  }}
                  onDragEnd={() => setDrag(null)}
                  className={cn(
                    "flex min-h-14 items-center gap-3 border-b px-3 py-2 last:border-b-0",
                    drag === i && "opacity-50",
                  )}
                >
                  {canWrite && (
                    <GripVertical
                      aria-hidden
                      className="size-4 shrink-0 cursor-grab text-muted-foreground"
                    />
                  )}
                  <span className="w-6 shrink-0 text-end text-muted-foreground text-sm tabular-nums">
                    {i + 1}
                  </span>
                  <button
                    type="button"
                    onClick={() => setOpen(g)}
                    className="flex min-w-0 flex-1 flex-col items-start gap-1 rounded-sm text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
                  >
                    <span
                      className={cn(
                        "max-w-full truncate font-medium text-sm",
                        !g.enabled && "text-muted-foreground",
                      )}
                    >
                      {g.name}
                    </span>
                    <span className="flex flex-wrap items-center gap-1">
                      <Badge variant="outline">{t(`ai.check_${g.check_kind}`)}</Badge>
                      <Badge variant="secondary">{t(`ai.stage_${g.stage}`)}</Badge>
                      <Badge
                        variant={
                          g.action === "block" ? "error" : g.action === "flag" ? "warning" : "info"
                        }
                      >
                        <span className="font-mono">{g.action}</span>
                      </Badge>
                      {(g.applies_to.models?.length || g.applies_to.keys?.length) && (
                        <span className="text-meta text-muted-foreground">{t("ai.scoped")}</span>
                      )}
                    </span>
                  </button>
                  {canWrite && (
                    <MoveButtons
                      name={g.name}
                      first={i === 0}
                      last={i === list.length - 1}
                      disabled={reorder.isPending}
                      onMove={(by) => commit(move(list, i, by))}
                    />
                  )}
                  <GuardSwitch guardrail={g} disabled={!canWrite} />
                </li>
              ))}
            </ol>
          </Panel>
        </div>
      )}
      {open !== null && (
        <GuardrailSheet
          key={open === "new" ? "new" : open.id}
          guardrail={open === "new" ? null : open}
          onClose={() => setOpen(null)}
        />
      )}
    </Page>
  );
}

function GuardSwitch({ guardrail: g, disabled }: { guardrail: Guardrail; disabled: boolean }) {
  const { env } = Route.useRouteContext();
  const update = useOpMutation("ai_guardrails.update", { onError: (e) => toast.error(e) });
  return (
    <Switch
      aria-label={t("ai.guardrail_enabled", { name: g.name })}
      checked={update.isPending ? !!update.variables?.enabled : g.enabled}
      disabled={disabled || update.isPending}
      onCheckedChange={(enabled) => update.mutate({ env_id: env.id, id: g.id, enabled })}
    />
  );
}

type Cfg = Record<string, string | boolean>;

const str = (v: unknown) => (v == null ? "" : typeof v === "string" ? v : String(v));
const lines = (v: unknown) =>
  Array.isArray(v)
    ? v.map((x) => (typeof x === "string" ? x : `${x.pattern} ${x.weight ?? 1}`)).join("\n")
    : "";

/** The stored config as form fields. */
function cfgOf(g: Guardrail | null): Cfg {
  const c = g?.config ?? {};
  return {
    detectors: lines(c.detectors),
    patterns: lines(c.patterns),
    case_insensitive: c.case_insensitive === true,
    max:
      g?.check_kind === "max_cost_micros"
        ? str(c.max != null ? Number(c.max) / 1e6 : "")
        : str(c.max),
    input_micros_per_mtok: str(c.input_micros_per_mtok),
    output_micros_per_mtok: str(c.output_micros_per_mtok),
    schema: pretty(c.schema),
    mode: str(c.mode) || "classifier",
    model: str(c.model),
    categories: lines(c.categories),
    threshold: str(c.threshold),
    timeout_ms: str(c.timeout_ms),
    on_error: str(c.on_error) || "block",
    roles: lines(c.roles),
    classifier_model: str(c.classifier_model),
  };
}

const n = (s: string | boolean) =>
  typeof s === "string" && s.trim() !== "" ? Number(s) : undefined;
const clean = (o: Record<string, unknown>) =>
  Object.fromEntries(
    Object.entries(o).filter(
      ([, v]) => v !== undefined && v !== "" && !(Array.isArray(v) && v.length === 0),
    ),
  );

// config keys the form edits; any other key (set through the API) is kept on save
const FORM_KEYS = new Set(Object.keys(cfgOf(null)));
const keptConfig = (g: Guardrail | null, kind: CheckKind) =>
  g && g.check_kind === kind
    ? Object.fromEntries(Object.entries(g.config ?? {}).filter(([k]) => !FORM_KEYS.has(k)))
    : {};

/** Form fields → the check's config (04 §14). */
function buildConfig(kind: CheckKind, c: Cfg): Record<string, unknown> {
  const list = (k: string) => parseIds(String(c[k] ?? ""));
  const patterns = () => parseLines(String(c.patterns ?? ""));
  switch (kind) {
    case "pii":
      return clean({ detectors: list("detectors"), patterns: patterns() });
    case "regex_deny":
      return clean({
        patterns: patterns(),
        case_insensitive: c.case_insensitive || undefined,
      });
    case "max_input_tokens":
      return clean({ max: n(c.max) });
    case "max_cost_micros":
      return clean({
        max: dollarsToMicros(String(c.max)) ?? undefined,
        input_micros_per_mtok: n(c.input_micros_per_mtok),
        output_micros_per_mtok: n(c.output_micros_per_mtok),
      });
    case "json_schema": {
      const s = parseJson(String(c.schema));
      return s.ok ? { schema: s.value } : {};
    }
    case "moderation":
      return clean({
        mode: c.mode,
        model: c.model || undefined,
        categories: list("categories"),
        threshold: n(c.threshold),
        timeout_ms: n(c.timeout_ms),
        on_error: c.on_error,
      });
    case "prompt_injection_heuristic":
      return clean({
        threshold: n(c.threshold),
        // "pattern weight" per line; a bare pattern weighs 1
        patterns: String(c.patterns)
          .split("\n")
          .map((l) => l.trim())
          .filter(Boolean)
          .map((l) => {
            const m = l.match(/^(.*\S)\s+(\d+(?:\.\d+)?)$/);
            return m ? { pattern: m[1], weight: Number(m[2]) } : l;
          }),
        roles: list("roles"),
        classifier_model: c.classifier_model || undefined,
        timeout_ms: n(c.timeout_ms),
        on_error: c.on_error,
      });
  }
}

function GuardrailSheet({
  guardrail: g,
  onClose,
}: {
  guardrail: Guardrail | null;
  onClose: () => void;
}) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "ai:write");
  const [name, setName] = useState(g?.name ?? "");
  const [kind, setKind] = useState<CheckKind>(g?.check_kind ?? "pii");
  const [stage, setStage] = useState<"pre" | "post">(g?.stage ?? "pre");
  const startAction = g?.action ?? "block";
  const [action, setAction] = useState(startAction.startsWith("route:") ? "route" : startAction);
  const [routeTo, setRouteTo] = useState(
    startAction.startsWith("route:") ? startAction.slice(6) : "",
  );
  const [streamMode, setStreamMode] = useState<"flag" | "buffered">(g?.stream_mode ?? "flag");
  const [models, setModels] = useState<string[]>(g?.applies_to.models ?? []);
  const [keys, setKeys] = useState((g?.applies_to.keys ?? []).join("\n"));
  const [cfg, setCfg] = useState<Cfg>(() => cfgOf(g));
  const [del, setDel] = useState(false);
  const setC = (k: string) => (v: string | boolean) => setCfg((c) => ({ ...c, [k]: v }));

  const effStage = PRE_ONLY.has(kind) ? "pre" : POST_ONLY.has(kind) ? "post" : stage;
  const actions: [string, string][] = [
    ["block", t("ai.guard_block")],
    ["flag", t("ai.guard_flag")],
    ...(REWRITES.has(kind) ? [["redact", t("ai.guard_redact")] as [string, string]] : []),
    ...(effStage === "pre" ? [["route", t("ai.guard_route")] as [string, string]] : []),
  ];
  const effAction = actions.some(([v]) => v === action) ? action : "block";
  const schemaOk =
    kind !== "json_schema" ||
    (parseJson(String(cfg.schema)).ok && String(cfg.schema).trim() !== "");
  const ok = name.trim() !== "" && schemaOk && (effAction !== "route" || routeTo.trim() !== "");

  const done = (msg: string) => {
    toast.success(msg);
    onClose();
  };
  const create = useOpMutation("ai_guardrails.create", {
    onSuccess: () => done(t("ai.guardrail_created", { name })),
  });
  const update = useOpMutation("ai_guardrails.update", {
    onSuccess: () => done(t("ai.guardrail_saved", { name })),
  });
  const remove = useOpMutation("ai_guardrails.delete", {
    onSuccess: () => done(t("ai.guardrail_deleted", { name })),
  });

  const body = {
    env_id: env.id,
    name: name.trim(),
    check_kind: kind,
    stage: effStage,
    action: effAction === "route" ? `route:${routeTo.trim()}` : effAction,
    config: { ...keptConfig(g, kind), ...buildConfig(kind, cfg) },
    applies_to: clean({ models: parseIds(models.join("\n")), keys: parseIds(keys) }),
    ...(effStage === "post" ? { stream_mode: streamMode } : {}),
  };

  return (
    <SheetForm
      open
      wide
      onOpenChange={(o) => !o && onClose()}
      title={g ? g.name : t("ai.guardrail_new")}
      description={t("ai.guardrail_body", { env: env.name })}
      submitLabel={g ? t("ai.save") : t("ai.create")}
      disabled={!ok || !canWrite}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        g ? update.mutate({ ...body, id: g.id }) : create.mutate({ ...body, enabled: true })
      }
      extra={
        g &&
        canWrite && (
          <Button type="button" variant="destructive-outline" onClick={() => setDel(true)}>
            {t("ai.delete")}
          </Button>
        )
      }
    >
      <FieldGroup title={t("ai.check")}>
        <TextField
          label={t("ai.name")}
          value={name}
          onChange={setName}
          autoFocus={!g}
          placeholder="Block card numbers"
        />
        <SelectField
          label={t("ai.check_kind")}
          value={kind}
          options={CHECK_KINDS.map((k): [CheckKind, string] => [k, t(`ai.check_${k}`)])}
          onChange={setKind}
          hint={t(`ai.check_${kind}_hint`)}
          disabled={!!g}
        />
        <div className="grid gap-4 sm:grid-cols-2">
          <SelectField
            label={t("ai.stage")}
            value={effStage}
            options={[
              ["pre", t("ai.stage_pre")],
              ["post", t("ai.stage_post")],
            ]}
            onChange={setStage}
            disabled={PRE_ONLY.has(kind) || POST_ONLY.has(kind)}
          />
          <SelectField
            label={t("ai.action")}
            value={effAction}
            options={actions}
            onChange={setAction}
          />
        </div>
        {effAction === "route" && (
          <ModelField
            label={t("ai.route_to")}
            value={routeTo}
            onChange={setRouteTo}
            hint={t("ai.guard_route_hint")}
          />
        )}
        {effStage === "post" && (
          <SelectField
            label={t("ai.stream_mode")}
            value={streamMode}
            options={[
              ["flag", t("ai.stream_flag")],
              ["buffered", t("ai.stream_buffered")],
            ]}
            onChange={setStreamMode}
          />
        )}
      </FieldGroup>

      <FieldGroup title={t("ai.config")}>
        <KindConfig kind={kind} cfg={cfg} set={setC} />
      </FieldGroup>

      <FieldGroup title={t("ai.applies_to")} description={t("ai.applies_to_body")}>
        <div className="grid gap-4 sm:grid-cols-2">
          <ModelListField
            label={t("ai.applies_models")}
            value={models}
            onChange={setModels}
            placeholder="smart"
          />
          <ListField
            label={t("ai.applies_keys")}
            value={keys}
            onChange={setKeys}
            placeholder="key_…"
          />
        </div>
      </FieldGroup>

      {g && (
        <ConfirmDelete
          open={del}
          onOpenChange={setDel}
          title={t("ai.guardrail_delete_title", { name: g.name })}
          description={t("ai.guardrail_delete_body")}
          pending={remove.isPending}
          error={remove.error}
          onConfirm={() => remove.mutate({ env_id: env.id, id: g.id })}
        />
      )}
    </SheetForm>
  );
}

function KindConfig({
  kind,
  cfg,
  set,
}: {
  kind: CheckKind;
  cfg: Cfg;
  set: (k: string) => (v: string | boolean) => void;
}) {
  const s = (k: string) => String(cfg[k] ?? "");
  const onError = (
    <SelectField
      label={t("ai.on_error")}
      value={s("on_error")}
      options={[
        ["block", t("ai.on_error_block")],
        ["allow", t("ai.on_error_allow")],
      ]}
      onChange={set("on_error")}
    />
  );
  switch (kind) {
    case "pii":
      return (
        <>
          <ListField
            label={t("ai.detectors")}
            value={s("detectors")}
            onChange={set("detectors")}
            placeholder={"email\ncard"}
            hint={t("ai.detectors_hint")}
          />
          <ListField
            label={t("ai.custom_patterns")}
            value={s("patterns")}
            onChange={set("patterns")}
            lines
            hint={t("ai.patterns_hint")}
          />
        </>
      );
    case "regex_deny":
      return (
        <>
          <ListField
            label={t("ai.patterns")}
            value={s("patterns")}
            onChange={set("patterns")}
            rows={4}
            lines
            hint={t("ai.patterns_hint")}
          />
          <ToggleRow
            label={t("ai.case_insensitive")}
            checked={cfg.case_insensitive === true}
            onChange={set("case_insensitive")}
          />
        </>
      );
    case "max_input_tokens":
      return (
        <TextField
          label={t("ai.max_tokens")}
          value={s("max")}
          type="number"
          onChange={set("max")}
          placeholder="32000"
        />
      );
    case "max_cost_micros":
      return (
        <>
          <TextField
            label={t("ai.max_cost")}
            value={s("max")}
            onChange={set("max")}
            placeholder="0.50"
            hint={t("ai.max_cost_hint")}
          />
          <div className="grid gap-4 sm:grid-cols-2">
            <TextField
              label={t("ai.input_price")}
              value={s("input_micros_per_mtok")}
              type="number"
              optional
              onChange={set("input_micros_per_mtok")}
            />
            <TextField
              label={t("ai.output_price")}
              value={s("output_micros_per_mtok")}
              type="number"
              optional
              onChange={set("output_micros_per_mtok")}
            />
          </div>
        </>
      );
    case "json_schema":
      return (
        <JsonField
          label={t("ai.json_schema")}
          value={s("schema")}
          onChange={set("schema")}
          rows={8}
          optional={false}
          hint={t("ai.json_schema_hint")}
        />
      );
    case "moderation":
      return (
        <>
          <div className="grid gap-4 sm:grid-cols-2">
            <SelectField
              label={t("ai.moderation_mode")}
              value={s("mode")}
              options={[
                ["classifier", t("ai.mode_classifier")],
                ["endpoint", t("ai.mode_endpoint")],
              ]}
              onChange={set("mode")}
            />
            <ModelTextField
              label={t("ai.model")}
              value={s("model")}
              optional
              placeholder="ket-guard"
              onChange={set("model")}
            />
          </div>
          {s("mode") === "endpoint" && (
            <ListField
              label={t("ai.categories")}
              value={s("categories")}
              onChange={set("categories")}
              placeholder="violence"
            />
          )}
          <div className="grid gap-4 sm:grid-cols-3">
            <TextField
              label={t("ai.threshold")}
              value={s("threshold")}
              optional
              placeholder="0.5"
              onChange={set("threshold")}
            />
            <TextField
              label={t("ai.timeout_ms")}
              value={s("timeout_ms")}
              type="number"
              optional
              placeholder="5000"
              onChange={set("timeout_ms")}
            />
            {onError}
          </div>
        </>
      );
    case "prompt_injection_heuristic":
      return (
        <>
          <TextField
            label={t("ai.threshold")}
            value={s("threshold")}
            optional
            placeholder="0.8"
            onChange={set("threshold")}
            hint={t("ai.injection_threshold_hint")}
          />
          <ListField
            label={t("ai.weighted_patterns")}
            value={s("patterns")}
            onChange={set("patterns")}
            rows={4}
            lines
            hint={t("ai.weighted_patterns_hint")}
          />
          <div className="grid gap-4 sm:grid-cols-2">
            <ListField
              label={t("ai.roles")}
              value={s("roles")}
              onChange={set("roles")}
              rows={2}
              placeholder={"user\ntool"}
            />
            <ModelTextField
              label={t("ai.classifier_model")}
              value={s("classifier_model")}
              optional
              onChange={set("classifier_model")}
            />
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <TextField
              label={t("ai.timeout_ms")}
              value={s("timeout_ms")}
              type="number"
              optional
              placeholder="5000"
              onChange={set("timeout_ms")}
            />
            {onError}
          </div>
        </>
      );
  }
}
