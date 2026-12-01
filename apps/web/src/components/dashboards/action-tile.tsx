// Action tiles (08 §2.5 "Action tiles"): a button that runs a deployed script's job (`jobs.run:<job>`) with a small
// form's values as the job's args (`dashboards.run_action`), asks first where the environment wants confirmations,
// and shows the run's result or error with a link to the invocation. The editor dialog picks the job among the
// environment's `jobs.run:*` handlers and defines the form's params.

import {
  Bell,
  Check,
  Download,
  type LucideIcon,
  Mail,
  Play,
  Plus,
  RefreshCw,
  Rocket,
  Send,
  Trash2,
  Undo2,
  Upload,
  X,
  Zap,
} from "lucide-react";
import { type FormEvent, useState } from "react";
import { ChoiceField } from "@/components/insights/fields";
import { EnvLink } from "@/components/scripts/parts";
import { Alert, AlertDescription } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { Tip } from "@/components/ui/tooltip";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  ACTION_PARAM_TYPES,
  type ActionParam,
  type ActionParamType,
  type Tile,
  type TileAction,
} from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

export const ACTION_ICONS: Record<string, LucideIcon> = {
  play: Play,
  zap: Zap,
  send: Send,
  "refresh-cw": RefreshCw,
  rocket: Rocket,
  "undo-2": Undo2,
  "trash-2": Trash2,
  mail: Mail,
  download: Download,
  upload: Upload,
  check: Check,
  bell: Bell,
};

interface RunResult {
  status: "ok" | "error";
  script: string;
  job: string;
  result?: unknown;
  error?: string | null;
  inv_id: string;
}

type Values = Record<string, string | boolean>;

const paramLabel = (p: ActionParam) => p.label || p.name;

/** The form's starting values: each param's default, as the input shows it. */
function initialValues(params: ActionParam[]): Values {
  return Object.fromEntries(
    params.map((p) => [
      p.name,
      p.type === "boolean"
        ? p.default === true
        : p.default == null
          ? ""
          : p.type === "json"
            ? JSON.stringify(p.default)
            : String(p.default),
    ]),
  );
}

/** The run's `params`: blank fields are left out (the server applies defaults and required); JSON is parsed. */
export function actionArgs(
  params: ActionParam[],
  values: Values,
): { args: Record<string, unknown> } | { error: string } {
  const args: Record<string, unknown> = {};
  for (const p of params) {
    const v = values[p.name];
    if (p.type === "boolean") {
      args[p.name] = v === true;
      continue;
    }
    if (typeof v !== "string" || v.trim() === "") {
      if (p.required) return { error: t("action.required", { name: paramLabel(p) }) };
      continue;
    }
    if (p.type === "json") {
      try {
        args[p.name] = JSON.parse(v);
      } catch {
        return { error: t("action.bad_json", { name: paramLabel(p) }) };
      }
    } else args[p.name] = v;
  }
  return { args };
}

export function ActionTileBody({
  tile,
  dashboardId,
  envId,
  confirmByDefault,
  canRun,
}: {
  tile: Tile;
  dashboardId: string;
  envId: string;
  /** the environment asks for confirmations (its "Ask for confirmation" switch) */
  confirmByDefault: boolean;
  /** jobs:write */
  canRun: boolean;
}) {
  const a = tile.action;
  const params = a?.params ?? [];
  const [values, setValues] = useState<Values>(() => initialValues(params));
  const [formError, setFormError] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<Record<string, unknown> | null>(null);
  const run = useOpMutation<RunResult>("dashboards.run_action");
  if (!a) return null;
  const Icon = ACTION_ICONS[a.icon ?? ""] ?? Play;
  const label = a.label || t("action.run");
  const confirm = a.confirm ?? confirmByDefault;

  const go = (args: Record<string, unknown>) => {
    setConfirming(null);
    run.mutate({ env_id: envId, id: dashboardId, tile_id: tile.id, params: args });
  };

  function submit(e: FormEvent) {
    e.preventDefault();
    const out = actionArgs(params, values);
    if ("error" in out) {
      setFormError(out.error);
      return;
    }
    setFormError(null);
    if (confirm) setConfirming(out.args);
    else go(out.args);
  }

  const button = (
    <Button
      type="submit"
      variant={a.style ?? "default"}
      disabled={!canRun}
      loading={run.isPending}
      className="self-start"
    >
      <Icon aria-hidden />
      {label}
    </Button>
  );
  const r = run.data;

  return (
    <form className="flex flex-col gap-3" onSubmit={submit} noValidate>
      {params.map((p) => (
        <ParamInput
          key={p.name}
          param={p}
          value={values[p.name] ?? ""}
          disabled={!canRun || run.isPending}
          onChange={(v) => setValues((s) => ({ ...s, [p.name]: v }))}
        />
      ))}
      {canRun ? (
        button
      ) : (
        <Tip label={t("action.no_permission")}>
          {/* a disabled button gets no pointer events: the wrapper carries the tooltip */}
          {/* biome-ignore lint/a11y/noNoninteractiveTabindex: focusable so keyboard users reach the tooltip */}
          <span tabIndex={0} className="self-start">
            {button}
          </span>
        </Tip>
      )}
      {formError && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {formError}
        </p>
      )}
      {run.error && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {errorMessage(run.error)}
        </p>
      )}
      {r && (
        <div role="status" className="flex flex-col gap-2">
          {r.status === "ok" ? (
            <p className="flex items-center gap-1.5 text-sm text-success-foreground">
              <Check aria-hidden className="size-4" />
              {t("action.done")}
            </p>
          ) : (
            <Alert variant="error">
              <X aria-hidden />
              <AlertDescription>{t("action.failed", { error: r.error ?? "" })}</AlertDescription>
            </Alert>
          )}
          {r.status === "ok" && r.result != null && (
            <JsonInspector value={r.result} label={t("action.result")} />
          )}
          <EnvLink
            to={`/scripts/${encodeURIComponent(r.script)}/invocations`}
            search={{ inv: r.inv_id }}
            className="text-meta text-muted-foreground underline-offset-4 hover:underline"
          >
            {t("action.view_invocation")}
          </EnvLink>
        </div>
      )}
      <AlertDialog open={!!confirming} onOpenChange={(o) => !o && setConfirming(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("action.confirm_title", { label })}</AlertDialogTitle>
            <AlertDialogDescription>
              {t("action.confirm_body", { job: `${a.script} · ${a.job}` })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant={a.style === "destructive" ? "destructive" : "default"}
              onClick={() => confirming && go(confirming)}
            >
              {label}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </form>
  );
}

function ParamInput({
  param: p,
  value,
  disabled,
  onChange,
}: {
  param: ActionParam;
  value: string | boolean;
  disabled: boolean;
  onChange: (v: string | boolean) => void;
}) {
  const label = paramLabel(p);
  if (p.type === "boolean")
    return (
      // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
      <label className="flex items-center gap-2 text-sm">
        <Checkbox
          checked={value === true}
          disabled={disabled}
          onCheckedChange={(v) => onChange(v === true)}
        />
        {label}
      </label>
    );
  if (p.type === "select")
    return (
      <ChoiceField
        label={label}
        value={typeof value === "string" && value ? value : undefined}
        options={(p.options ?? []).map((o) => ({ value: o, label: o }))}
        onChange={onChange}
      />
    );
  const text = typeof value === "string" ? value : "";
  return (
    <Field>
      <FieldLabel>
        {label}
        {p.required && <span className="text-muted-foreground"> *</span>}
      </FieldLabel>
      {p.type === "json" ? (
        <Textarea
          rows={3}
          className="font-mono"
          value={text}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        />
      ) : (
        <Input
          type={p.type === "number" ? "number" : p.type === "date" ? "date" : "text"}
          inputMode={p.type === "number" ? "decimal" : undefined}
          placeholder={p.type === "user" ? t("action.user_placeholder") : undefined}
          value={text}
          disabled={disabled}
          required={p.required}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
    </Field>
  );
}

/** Adds or edits an action tile: the job it runs, the button, and the form's params. */
export function ActionTileDialog({
  open,
  envId,
  initial,
  onClose,
  onSave,
}: {
  open: boolean;
  envId: string;
  initial?: { title?: string; action?: TileAction };
  onClose: () => void;
  onSave: (v: { title?: string; action: TileAction }) => Promise<unknown>;
}) {
  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        {open && <ActionForm envId={envId} initial={initial} onClose={onClose} onSave={onSave} />}
      </DialogPopup>
    </Dialog>
  );
}

const NEW_PARAM: ActionParam = { name: "", type: "text" };

function ActionForm({
  envId,
  initial,
  onClose,
  onSave,
}: {
  envId: string;
  initial?: { title?: string; action?: TileAction };
  onClose: () => void;
  onSave: (v: { title?: string; action: TileAction }) => Promise<unknown>;
}) {
  const handlers = useOpQuery<{ hooks?: { hook: string; handlers?: { script?: string }[] }[] }>(
    "script_handlers.list",
    { env_id: envId },
  );
  const jobs = (handlers.data?.hooks ?? [])
    .filter((h) => h.hook.startsWith("jobs.run:"))
    .flatMap((h) =>
      (h.handlers ?? []).map((x) => ({ script: x.script ?? "", job: h.hook.slice(9) })),
    );
  const a = initial?.action;
  const [title, setTitle] = useState(initial?.title ?? "");
  const [job, setJob] = useState(a ? `${a.script}|${a.job}` : "");
  const [label, setLabel] = useState(a?.label ?? "");
  const [icon, setIcon] = useState(a?.icon ?? "play");
  const [style, setStyle] = useState<NonNullable<TileAction["style"]>>(a?.style ?? "default");
  const [confirm, setConfirm] = useState<"env" | "on" | "off">(
    a?.confirm == null ? "env" : a.confirm ? "on" : "off",
  );
  const [params, setParams] = useState<ActionParam[]>(a?.params ?? []);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const jobOptions = [
    ...jobs.map((j) => ({ value: `${j.script}|${j.job}`, label: `${j.script} · ${j.job}` })),
    // a job no longer deployed here stays pickable as it is
    ...(a && !jobs.some((j) => j.script === a.script && j.job === a.job)
      ? [{ value: `${a.script}|${a.job}`, label: `${a.script} · ${a.job}` }]
      : []),
  ];
  const setParam = (i: number, patch: Partial<ActionParam>) =>
    setParams((ps) => ps.map((p, j) => (j === i ? { ...p, ...patch } : p)));

  async function submit(e: FormEvent) {
    e.preventDefault();
    const [script, name] = job.split("|");
    if (!script || !name) return;
    const action: TileAction = {
      script,
      job: name,
      ...(label.trim() ? { label: label.trim() } : {}),
      icon,
      style,
      ...(confirm === "env" ? {} : { confirm: confirm === "on" }),
      params: params.map(cleanParam),
    };
    setBusy(true);
    setError(null);
    try {
      await onSave({ ...(title.trim() ? { title: title.trim() } : {}), action });
      onClose();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <form onSubmit={(e) => void submit(e)}>
      <DialogHeader>
        <DialogTitle>{a ? t("action.edit") : t("action.add")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <ChoiceField
          label={t("action.job")}
          value={job || undefined}
          options={jobOptions}
          onChange={setJob}
        />
        {!handlers.isPending && jobOptions.length === 0 && (
          <p className="text-muted-foreground text-sm">{t("action.no_jobs")}</p>
        )}
        <div className="grid grid-cols-2 gap-3">
          <Field>
            <FieldLabel>{t("action.label")}</FieldLabel>
            <Input
              value={label}
              placeholder={t("action.run")}
              maxLength={60}
              onChange={(e) => setLabel(e.target.value)}
            />
          </Field>
          <Field>
            <FieldLabel>
              {t("dash.tile_title")}{" "}
              <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
            </FieldLabel>
            <Input value={title} maxLength={200} onChange={(e) => setTitle(e.target.value)} />
          </Field>
          <ChoiceField
            label={t("action.icon")}
            value={icon}
            options={Object.entries(ACTION_ICONS).map(([k, I]) => ({
              value: k,
              label: k,
              icon: <I aria-hidden />,
            }))}
            onChange={setIcon}
          />
          <ChoiceField
            label={t("action.style")}
            value={style}
            options={(["default", "outline", "destructive"] as const).map((s) => ({
              value: s,
              label: t(`action.style_${s}`),
            }))}
            onChange={setStyle}
          />
          <ChoiceField
            label={t("action.confirm")}
            value={confirm}
            options={(["env", "on", "off"] as const).map((c) => ({
              value: c,
              label: t(`action.confirm_${c}`),
            }))}
            onChange={setConfirm}
          />
        </div>
        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 font-medium text-sm">{t("action.params")}</legend>
          {params.map((p, i) => (
            <ParamRow
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are edited in place, their name may be blank
              key={i}
              param={p}
              index={i}
              onChange={(patch) => setParam(i, patch)}
              onRemove={() => setParams((ps) => ps.filter((_, j) => j !== i))}
            />
          ))}
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="self-start"
            disabled={params.length >= 20}
            onClick={() => setParams((ps) => [...ps, { ...NEW_PARAM }])}
          >
            <Plus aria-hidden />
            {t("action.add_param")}
          </Button>
        </fieldset>
        {!!error && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {errorMessage(error)}
          </p>
        )}
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button type="submit" loading={busy} disabled={!job}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}

/** A param as stored: no empty label, options only on a select, a typed default. */
function cleanParam(p: ActionParam): ActionParam {
  const out: ActionParam = { name: p.name.trim(), type: p.type };
  if (p.label?.trim()) out.label = p.label.trim();
  if (p.required) out.required = true;
  if (p.type === "select") out.options = (p.options ?? []).filter((o) => o.trim());
  const d = p.default;
  if (p.type === "boolean") {
    if (d === true) out.default = true;
  } else if (typeof d === "string" && d.trim() !== "") {
    if (p.type === "number" && Number.isFinite(Number(d))) out.default = Number(d);
    else if (p.type === "json") {
      try {
        out.default = JSON.parse(d);
      } catch {
        out.default = d;
      }
    } else out.default = d;
  } else if (d != null && typeof d !== "string") out.default = d;
  return out;
}

function ParamRow({
  param: p,
  index,
  onChange,
  onRemove,
}: {
  param: ActionParam;
  index: number;
  onChange: (patch: Partial<ActionParam>) => void;
  onRemove: () => void;
}) {
  const n = index + 1;
  const d = p.default;
  const defaultText = d == null ? "" : typeof d === "string" ? d : JSON.stringify(d);
  return (
    <div className="flex flex-col gap-2 rounded-lg border p-2">
      <div className="flex flex-wrap items-end gap-2">
        <Input
          aria-label={t("action.param_name", { n })}
          placeholder={t("action.param_name_placeholder")}
          className="w-36 font-mono"
          value={p.name}
          required
          pattern="[A-Za-z_][A-Za-z0-9_]*"
          maxLength={64}
          onChange={(e) => onChange({ name: e.target.value })}
        />
        <Input
          aria-label={t("action.param_label", { n })}
          placeholder={t("action.label")}
          className="w-40"
          value={p.label ?? ""}
          maxLength={100}
          onChange={(e) => onChange({ label: e.target.value })}
        />
        <ChoiceField
          label={t("action.param_type", { n })}
          hideLabel
          className="w-32"
          value={p.type}
          options={ACTION_PARAM_TYPES.map((ty) => ({
            value: ty,
            label: t(`action.type_${ty}` as MessageKey),
          }))}
          onChange={(type: ActionParamType) =>
            onChange({ type, default: undefined, options: type === "select" ? [] : undefined })
          }
        />
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
        <label className="flex items-center gap-2 text-sm">
          <Switch checked={!!p.required} onCheckedChange={(v) => onChange({ required: v })} />
          {t("action.required_switch")}
        </label>
        <Button
          type="button"
          variant="ghost"
          size="icon-sm"
          className="ms-auto"
          aria-label={t("action.remove_param", { n })}
          onClick={onRemove}
        >
          <Trash2 aria-hidden />
        </Button>
      </div>
      <div className="flex flex-wrap gap-2">
        {p.type === "boolean" ? (
          // biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label
          <label className="flex items-center gap-2 text-sm">
            <Switch checked={d === true} onCheckedChange={(v) => onChange({ default: v })} />
            {t("action.default_on")}
          </label>
        ) : (
          <Input
            aria-label={t("action.param_default", { n })}
            placeholder={t("action.default")}
            className="w-48"
            value={defaultText}
            onChange={(e) => onChange({ default: e.target.value })}
          />
        )}
        {p.type === "select" && (
          <Input
            aria-label={t("action.param_options", { n })}
            placeholder={t("action.options_placeholder")}
            className="min-w-48 flex-1"
            value={(p.options ?? []).join(", ")}
            onChange={(e) => onChange({ options: e.target.value.split(",").map((o) => o.trim()) })}
          />
        )}
      </div>
    </div>
  );
}
