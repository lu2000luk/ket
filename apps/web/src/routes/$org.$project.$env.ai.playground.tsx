// AI playground (08 §2.5 `/ai/playground` [added], 04 §15.2, #83/#144/#168; redesigned in Milestone F, owner item 3e).
// Two modes in `?mode=`:
// - compare: a builder. The config column holds the conversation (system + user/assistant turns, `{{variables}}`
//   filled on run, loaded from a request preset or a prompt version) and the request parameters the chosen models'
//   catalog capabilities support. The result side is one column per model (1–4, a ModelCombobox with recents in its
//   header) that streams its answer: the page opens `ai_playground.stream` with a run id it chose, starts
//   `ai_playground.run` with `stream: true` after `ready`, and the run's answer settles every column (it is also the
//   fallback when the stream cannot open). Each answer shows latency, first token, tokens and cost, opens its row in
//   the request log, continues the conversation, is scored (ai_evals.score), added to a dataset, or saved as a prompt
//   version or a request preset;
// - decide: a smartDecide form (classify, boolean, pickModel) on ai_decide.run, showing the choice and confidence.
import { useQueries } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ArrowUpRight, CornerDownLeft, Play, Plus, Trash2, X } from "lucide-react";
import { type KeyboardEvent, useEffect, useRef, useState } from "react";
import {
  catalogQuery,
  ModelCombobox,
  readRecent,
  rememberRecent,
} from "@/components/ai/model-combobox";
import { Cost, Mono } from "@/components/ai-obs/parts";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { OverflowMenu, Page, PageHeader, Panel } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { MenuItem } from "@/components/ui/menu";
import { Picker, type PickerOption } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import {
  type CatalogModel,
  PRESET_NAME,
  type Preset,
  type Provider,
  perMtok,
  shortTokens,
} from "@/lib/ai";
import {
  type Dataset,
  type Evaluator,
  fmtMs,
  type PlaygroundResult,
  type Prompt,
  type PromptVersion,
  type TemplateMessage,
} from "@/lib/ai-obs";
import { ApiError, opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import {
  EMPTY_PARAMS,
  fillVariables,
  fromParams,
  fromTemplate,
  newRunId,
  type ParamForm,
  type ParamSupport,
  paramSupport,
  runStreamPath,
  stopList,
  type Turn,
  toParams,
  toTemplate,
  variablesOf,
} from "@/lib/playground";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

type Mode = "compare" | "decide";

export const Route = createFileRoute("/$org/$project/$env/ai/playground")({
  validateSearch: (s: Record<string, unknown>): { mode?: Mode } =>
    s.mode === "decide" ? { mode: "decide" } : {},
  component: PlaygroundPage,
});

function PlaygroundPage() {
  const { project } = Route.useRouteContext();
  const { mode = "compare" } = Route.useSearch();
  const navigate = useNavigate();
  return (
    <Page>
      <PageHeader title={t("aio.playground_title")} />
      <Tabs
        value={mode}
        onValueChange={(v) =>
          void navigate({ to: ".", search: v === "decide" ? { mode: "decide" } : {} })
        }
      >
        <TabsList aria-label={t("aio.views")}>
          <TabsTab value="compare">{t("aio.compare")}</TabsTab>
          <TabsTab value="decide">{t("aio.decide")}</TabsTab>
        </TabsList>
      </Tabs>
      {!can(project, "ai:write") ? (
        <EmptyState variant="error" title={t("aio.needs_write")} />
      ) : mode === "compare" ? (
        <Compare />
      ) : (
        <Decide />
      )}
    </Page>
  );
}

const MAX_MODELS = 4;

/** One result column: its model, and the answer of the last run it took part in. */
interface Col {
  key: number;
  model: string;
  running: boolean;
  text: string;
  result: PlaygroundResult | null;
  /** what the last run sent this column: its answer's actions use it, and it is stale once the editor differs */
  ran: Ran | null;
}

interface Ran {
  model: string;
  /** the filled messages and params, to compare with the editor */
  sig: string;
  /** the messages as sent (variables filled) */
  messages: TemplateMessage[];
  /** the editor's messages and system text with their `{{variables}}`, for saving as a prompt or preset */
  template: TemplateMessage[];
  system: string;
  params: Record<string, unknown>;
}

const col = (key: number, model = ""): Col => ({
  key,
  model,
  running: false,
  text: "",
  result: null,
  ran: null,
});

/** The catalog rows of the chosen direct names (aliases and unknown names map to null). */
function useCatalogData(names: string[]): Map<string, CatalogModel["data"] | null> {
  const { org, project, env } = Route.useRouteContext();
  const api = useApi();
  const providers = useOpQuery<{ providers: Provider[] }>(
    "ai_providers.list",
    { org_id: org.id, project_id: project.id, env_id: env.id, limit: 200 },
    { enabled: names.some((n) => n.includes("/")), retry: false, staleTime: 60_000 },
  );
  const list = providers.data?.providers ?? [];
  const results = useQueries({
    queries: names.map((n) => {
      const filter = catalogQuery(n, undefined, list);
      return {
        ...opQuery<{ models: CatalogModel[] }>(api, "ai_catalog.list", {
          env_id: env.id,
          limit: 50,
          ...filter,
        }),
        // only a `<slug>/<model>` of a known provider can be a catalog row
        enabled: !!filter.provider_id,
        retry: false,
        staleTime: 60_000,
      };
    }),
  });
  return new Map(
    names.map((n, i) => [n, results[i]?.data?.models.find((m) => m.model === n)?.data ?? null]),
  );
}

function Compare() {
  const { env, project } = Route.useRouteContext();
  const api = useApi();
  const [cols, setCols] = useState<Col[]>(() => [col(0), col(1)]);
  const nextKey = useRef(2);
  const [system, setSystem] = useState("");
  const [turns, setTurns] = useState<Turn[]>([{ role: "user", content: "" }]);
  const [vars, setVars] = useState<Record<string, string>>({});
  const [form, setForm] = useState<ParamForm>(EMPTY_PARAMS);
  const [running, setRunning] = useState(false);
  const stream = useRef<AbortController | null>(null);
  const focusTurn = useRef<number | null>(null);
  useEffect(() => () => stream.current?.abort(), []);

  const names = [...new Set(cols.map((c) => c.model.trim()).filter(Boolean))];
  const data = useCatalogData(names);
  const support = paramSupport(names.map((n) => [n, data.get(n) ?? null]));
  const { params, bad } = toParams(form, support);
  const template = toTemplate(system, turns);
  const filled = fillVariables(template, vars);
  const sig = JSON.stringify([filled, params]);
  const variables = variablesOf(template);
  const missing = variables.filter((v) => !vars[v]?.trim());
  const ready =
    names.length > 0 &&
    !running &&
    bad.length === 0 &&
    missing.length === 0 &&
    template.some((m) => m.role !== "system");

  const patch = (key: number, f: (c: Col) => Col) =>
    setCols((cs) => cs.map((c) => (c.key === key ? f(c) : c)));

  async function run() {
    if (!ready) return;
    // one column per distinct model: a model picked twice runs once, its later columns stay as they are
    const plan = names.map((n) => cols.find((c) => c.model.trim() === n) as Col);
    const byIndex = plan.map((c) => c.key);
    const sent = { sig, messages: filled, template, system, params };
    setRunning(true);
    setCols((cs) =>
      cs.map((c) =>
        byIndex.includes(c.key)
          ? { ...c, running: true, text: "", result: null, ran: { ...sent, model: c.model.trim() } }
          : c,
      ),
    );
    stream.current?.abort();
    const ctl = new AbortController();
    stream.current = ctl;
    const runId = newRunId();
    // only models that answered become recents: a typo must not outrank the aliases
    const answered = new Set<string>();
    // a column settles once: a failing run call must not overwrite answers the stream already delivered
    const settle = (rs: PlaygroundResult[]) => {
      rs.forEach((r, k) => {
        if (r.ok) answered.add(names[r.index ?? k]);
      });
      setCols((cs) =>
        cs.map((c) => {
          const i = byIndex.indexOf(c.key);
          const r = rs.find((x, k) => (x.index ?? k) === i);
          return i < 0 || !r || !c.running
            ? c
            : { ...c, running: false, text: r.text ?? "", result: r };
        }),
      );
    };
    // deltas are buffered and flushed once per frame: a fast model must not re-render per token
    let buf: Record<number, string> = {};
    let frame = 0;
    const flush = () => {
      frame = 0;
      const b = buf;
      buf = {};
      setCols((cs) =>
        cs.map((c) => {
          const i = byIndex.indexOf(c.key);
          return i >= 0 && b[i] && c.running ? { ...c, text: c.text + b[i] } : c;
        }),
      );
    };
    let call: Promise<void> | null = null;
    const start = () => {
      call ??= api
        .op<{ results?: PlaygroundResult[] }>("ai_playground.run", {
          env_id: env.id,
          targets: names,
          messages: filled,
          ...(Object.keys(params).length ? { params } : {}),
          run_id: runId,
          stream: true,
        })
        .then(
          (out) => settle(out.results ?? []),
          (e: unknown) => {
            toast.error(e);
            const message = e instanceof Error ? e.message : String(e);
            const code = e instanceof ApiError ? e.code : "error";
            settle(
              names.map((model, index) => ({ index, model, ok: false, error: { code, message } })),
            );
          },
        )
        // the answer settled every column: a stream still waiting (a buffering proxy) is closed
        .finally(() => ctl.abort());
      return call;
    };
    // `ready` never came (a proxy holds the stream back): run anyway, the answer fills the columns
    const fallback = setTimeout(() => void start(), 2000);
    try {
      for await (const m of api.sse<Record<string, unknown>>(runStreamPath(env.id, runId), {
        signal: ctl.signal,
      })) {
        if (m.event === "ready") void start();
        else if (m.event === "delta") {
          const d = m.data as { index?: number; text?: string };
          if (typeof d.index === "number" && d.text) buf[d.index] = (buf[d.index] ?? "") + d.text;
          if (!frame) frame = requestAnimationFrame(flush);
        } else if (m.event === "result") {
          const r = m.data as PlaygroundResult;
          if (typeof r.index === "number") settle([r]);
        } else if (m.event === "done") break;
      }
    } catch {
      // the stream could not open or broke: the run's own answer still fills every column
    }
    clearTimeout(fallback);
    if (frame) cancelAnimationFrame(frame);
    await start();
    const ok = names.filter((n) => answered.has(n));
    if (ok.length) rememberRecent(project.id, ok);
    if (stream.current === ctl) stream.current = null;
    setRunning(false);
  }

  const setTurn = (i: number, next: Turn | null) =>
    setTurns((ts) =>
      next ? ts.map((x, j) => (j === i ? next : x)) : ts.filter((_, j) => j !== i),
    );

  const addTurn = (role?: Turn["role"]) => {
    focusTurn.current = turns.length;
    setTurns((ts) => [
      ...ts,
      { role: role ?? (ts.at(-1)?.role === "user" ? "assistant" : "user"), content: "" },
    ]);
  };

  /** The answer becomes the assistant turn and a new user turn waits for the next message. */
  const continueWith = (text: string) => {
    focusTurn.current = turns.filter((x) => x.content.trim()).length + 1;
    setTurns((ts) => [
      ...ts.filter((x) => x.content.trim()),
      { role: "assistant", content: text },
      { role: "user", content: "" },
    ]);
  };

  const load = (p: {
    system?: string;
    template?: TemplateMessage[];
    model?: string;
    params?: Record<string, unknown> | null;
  }) => {
    if (p.template) {
      const e = fromTemplate(p.template);
      setSystem(e.system);
      setTurns(e.turns);
    } else if (p.system != null) setSystem(p.system);
    setForm(fromParams(p.params));
    const model = p.model;
    if (model)
      setCols((cs) =>
        cs.some((c) => c.model.trim() === model)
          ? cs
          : cs.map((c, i) => (i === 0 ? { ...col(c.key, model) } : c)),
      );
  };

  const onKeyDown = (e: KeyboardEvent) => {
    // Mod+Enter runs from anywhere in the builder, not from its dialogs (their portals bubble through this tree)
    if (
      e.key === "Enter" &&
      (e.metaKey || e.ctrlKey) &&
      !(e.target as Element).closest?.("[role=dialog],[role=alertdialog]")
    ) {
      e.preventDefault();
      void run();
    }
  };

  const config = (
    <>
      <Panel className="flex flex-col gap-4 p-4">
        <div className="flex items-center justify-between gap-2">
          <h2 className="text-section">{t("aio.messages")}</h2>
          <LoadPicker onLoad={load} />
        </div>
        <Field>
          <FieldLabel>{t("aio.system")}</FieldLabel>
          <Textarea rows={2} value={system} onChange={(e) => setSystem(e.target.value)} />
        </Field>
        {turns.map((x, i) => (
          <TurnField
            // biome-ignore lint/suspicious/noArrayIndexKey: turns are positional
            key={i}
            n={i + 1}
            turn={x}
            focus={focusTurn.current === i}
            onFocused={() => {
              focusTurn.current = null;
            }}
            onChange={(next) => setTurn(i, next)}
            onRemove={turns.length > 1 ? () => setTurn(i, null) : undefined}
          />
        ))}
        <Button
          type="button"
          size="sm"
          variant="ghost"
          className="self-start"
          onClick={() => addTurn()}
        >
          <Plus aria-hidden />
          {t("aio.add_message")}
        </Button>
        {variables.length > 0 && (
          <fieldset className="flex flex-col gap-3 border-t pt-4">
            <legend className="float-left mb-1 text-meta font-medium text-muted-foreground">
              {t("aio.variables")}
            </legend>
            {variables.map((v) => (
              <Field key={v}>
                <FieldLabel className="font-mono text-mono">{v}</FieldLabel>
                <Textarea
                  rows={1}
                  value={vars[v] ?? ""}
                  onChange={(e) => setVars({ ...vars, [v]: e.target.value })}
                />
              </Field>
            ))}
          </fieldset>
        )}
      </Panel>
      <Panel className="flex flex-col gap-4 p-4">
        <h2 className="text-section">{t("aio.parameters")}</h2>
        <ParamsForm form={form} support={support} bad={bad} onChange={setForm} />
      </Panel>
      <Button
        type="button"
        className="self-start"
        loading={running}
        disabled={!ready}
        tooltip={missing.length ? t("aio.variable_missing") : t("aio.run_col")}
        shortcut="run"
        onClick={() => void run()}
      >
        <Play aria-hidden />
        {names.length > 1 ? t("aio.run", { n: names.length }) : t("aio.run_col")}
      </Button>
    </>
  );

  return (
    <div
      onKeyDownCapture={onKeyDown}
      className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[360px_minmax(0,1fr)] lg:items-start"
    >
      <div className="flex min-w-0 flex-col gap-3">{config}</div>
      <section aria-label={t("aio.results")} className="flex min-w-0 flex-col gap-3">
        <div
          className="grid min-w-0 gap-3"
          style={{ gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 17rem), 1fr))" }}
        >
          {cols.map((c, i) => (
            <ModelColumn
              key={c.key}
              n={i + 1}
              c={c}
              data={data.get(c.model.trim()) ?? null}
              sig={sig}
              onModel={(model) => patch(c.key, (x) => ({ ...x, model }))}
              onRemove={
                cols.length > 1 && !c.running
                  ? () => setCols((cs) => cs.filter((x) => x.key !== c.key))
                  : undefined
              }
              onContinue={continueWith}
            />
          ))}
        </div>
        {cols.length < MAX_MODELS && (
          <Button
            type="button"
            size="sm"
            variant="ghost"
            className="self-start"
            onClick={() => setCols((cs) => [...cs, col(nextKey.current++)])}
          >
            <Plus aria-hidden />
            {t("aio.add_model")}
          </Button>
        )}
      </section>
    </div>
  );
}

function TurnField({
  n,
  turn,
  focus,
  onFocused,
  onChange,
  onRemove,
}: {
  n: number;
  turn: Turn;
  focus: boolean;
  onFocused: () => void;
  onChange: (t: Turn) => void;
  onRemove?: () => void;
}) {
  const ref = useRef<HTMLTextAreaElement>(null);
  useEffect(() => {
    if (focus) {
      ref.current?.focus();
      onFocused();
    }
  }, [focus, onFocused]);
  const other = turn.role === "user" ? "assistant" : "user";
  return (
    <div className="flex flex-col gap-1.5">
      <div className="flex h-6 items-center gap-1">
        <Button
          type="button"
          size="xs"
          variant="ghost"
          className="-ms-2 text-muted-foreground"
          tooltip={t("aio.switch_role", { role: t(`aio.role_${other}`) })}
          onClick={() => onChange({ ...turn, role: other })}
        >
          {t(`aio.role_${turn.role}`)}
        </Button>
        {onRemove && (
          <Button
            type="button"
            size="icon-xs"
            variant="ghost"
            className="ms-auto"
            aria-label={t("aio.remove_message", { n })}
            onClick={onRemove}
          >
            <Trash2 aria-hidden />
          </Button>
        )}
      </div>
      <Textarea
        ref={ref}
        rows={turn.role === "user" ? 3 : 2}
        aria-label={t("aio.message_n", { n, role: t(`aio.role_${turn.role}`) })}
        value={turn.content}
        onChange={(e) => onChange({ ...turn, content: e.target.value })}
      />
    </div>
  );
}

/** One field per supported parameter; the rare ones behind "+" chips (DESIGN.md "Rare fields are hidden until set"). */
function ParamsForm({
  form,
  support,
  bad,
  onChange,
}: {
  form: ParamForm;
  support: ParamSupport;
  bad: string[];
  onChange: (f: ParamForm) => void;
}) {
  const set = (k: keyof ParamForm) => (v: string) => onChange({ ...form, [k]: v });
  const ignored = (names: string[]) =>
    names.length ? t("aio.ignored_by", { models: names.join(", ") }) : undefined;
  const num = (
    k: "temperature" | "top_p" | "max_tokens" | "seed" | "presence_penalty" | "frequency_penalty",
    label: string,
    opts: { hint?: string; error: string },
  ) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        size="sm"
        inputMode="decimal"
        value={form[k]}
        aria-invalid={bad.includes(k) || undefined}
        onChange={(e) => set(k)(e.target.value)}
      />
      {bad.includes(k) ? (
        <FieldDescription className="text-destructive-foreground">{opts.error}</FieldDescription>
      ) : (
        opts.hint && <FieldDescription>{opts.hint}</FieldDescription>
      )}
    </Field>
  );
  const extra = Object.entries(form.extra);
  return (
    <div className="flex flex-col gap-4">
      <div className="grid grid-cols-2 gap-3">
        {support.sampling &&
          num("temperature", t("aio.temperature"), {
            error: t("aio.range", { min: 0, max: 2 }),
            hint: ignored(support.notFor.sampling),
          })}
        {num("max_tokens", t("aio.max_tokens"), {
          error: t("aio.whole_number"),
          hint: support.maxOutput
            ? t("aio.up_to", { n: shortTokens(support.maxOutput) })
            : undefined,
        })}
        {support.efforts.length > 0 && (
          <Field>
            <FieldLabel>{t("aio.reasoning_effort")}</FieldLabel>
            <Choice
              size="sm"
              className="w-full"
              label={t("aio.reasoning_effort")}
              value={form.reasoning_effort}
              options={[
                { value: "", label: t("aio.effort_default") },
                // a loaded level no chosen model lists stays visible, not silently replaced
                ...[
                  ...support.efforts,
                  ...(form.reasoning_effort && !support.efforts.includes(form.reasoning_effort)
                    ? [form.reasoning_effort]
                    : []),
                ].map((e) => ({ value: e, label: e })),
              ]}
              onChange={set("reasoning_effort")}
            />
            {ignored(support.notFor.efforts) && (
              <FieldDescription>{ignored(support.notFor.efforts)}</FieldDescription>
            )}
          </Field>
        )}
      </div>
      {support.json && (
        <div className="flex flex-col gap-1">
          <Label className="flex items-center gap-2 font-normal">
            <Switch checked={form.json} onCheckedChange={(v) => onChange({ ...form, json: !!v })} />
            {t("aio.json_output")}
          </Label>
          {ignored(support.notFor.json) && (
            <span className="text-meta text-muted-foreground">{ignored(support.notFor.json)}</span>
          )}
        </div>
      )}
      {extra.length > 0 && (
        <ul className="flex flex-wrap gap-1.5" aria-label={t("aio.extra_params")}>
          {extra.map(([k, v]) => (
            <li key={k} className="flex h-6 items-center gap-1 rounded-sm bg-muted ps-2 text-meta">
              <span className="font-mono text-mono">{k}</span>
              <span className="max-w-40 truncate text-muted-foreground">{JSON.stringify(v)}</span>
              <Button
                type="button"
                size="icon-xs"
                variant="ghost"
                aria-label={t("aio.remove_param", { name: k })}
                onClick={() => {
                  const { [k]: _, ...rest } = form.extra;
                  onChange({ ...form, extra: rest });
                }}
              >
                <X aria-hidden />
              </Button>
            </li>
          ))}
        </ul>
      )}
      {support.sampling && (
        <OptionalFields>
          <OptionalField label={t("aio.top_p")} set={form.top_p !== ""}>
            {num("top_p", t("aio.top_p"), { error: t("aio.range", { min: 0, max: 1 }) })}
          </OptionalField>
          <OptionalField label={t("aio.seed")} set={form.seed !== ""}>
            {num("seed", t("aio.seed"), { error: t("aio.whole_number_any") })}
          </OptionalField>
          <OptionalField label={t("aio.stop")} set={form.stop !== ""}>
            <Field>
              <FieldLabel>{t("aio.stop")}</FieldLabel>
              <Textarea
                rows={2}
                className="font-mono text-mono"
                value={form.stop}
                onChange={(e) => set("stop")(e.target.value)}
              />
              <FieldDescription>
                {stopList(form.stop).length >= 4 ? t("aio.stop_max") : t("aio.stop_hint")}
              </FieldDescription>
            </Field>
          </OptionalField>
          <OptionalField label={t("aio.presence_penalty")} set={form.presence_penalty !== ""}>
            {num("presence_penalty", t("aio.presence_penalty"), {
              error: t("aio.range", { min: -2, max: 2 }),
            })}
          </OptionalField>
          <OptionalField label={t("aio.frequency_penalty")} set={form.frequency_penalty !== ""}>
            {num("frequency_penalty", t("aio.frequency_penalty"), {
              error: t("aio.range", { min: -2, max: 2 }),
            })}
          </OptionalField>
        </OptionalFields>
      )}
    </div>
  );
}

/** Load a request preset (system, model, params) or a prompt version (messages, model, params) into the editor. */
function LoadPicker({
  onLoad,
}: {
  onLoad: (p: {
    system?: string;
    template?: TemplateMessage[];
    model?: string;
    params?: Record<string, unknown> | null;
  }) => void;
}) {
  const { project, env } = Route.useRouteContext();
  const api = useApi();
  const presets = useOpQuery<{ presets: Preset[] }>(
    "ai_presets.list",
    { project_id: project.id, limit: 200 },
    { retry: false },
  );
  const prompts = useOpQuery<{ prompts: Prompt[] }>(
    "ai_prompts.list",
    { project_id: project.id, limit: 200 },
    { retry: false },
  );
  const options: PickerOption[] = [
    ...(presets.data?.presets ?? []).map((p) => ({
      value: `preset:${p.id}`,
      label: p.name,
      hint: p.template.model,
      group: t("aio.load_presets"),
    })),
    ...(prompts.data?.prompts ?? []).map((p) => {
      const label = p.labels?.find((l) => l.env_id === env.id && l.label === "production");
      return {
        value: `prompt:${p.slug}`,
        label: p.slug,
        hint:
          label?.version != null
            ? `v${label.version}`
            : p.latest_version
              ? `v${p.latest_version}`
              : undefined,
        group: t("aio.load_prompts"),
      };
    }),
  ];
  const pick = async (v: string | null) => {
    if (!v) return;
    try {
      if (v.startsWith("preset:")) {
        const p = presets.data?.presets.find((x) => `preset:${x.id}` === v);
        if (!p) return;
        onLoad({
          system: p.template.system ?? "",
          model: p.template.model,
          params: p.template.params,
        });
        toast.success(t("aio.loaded", { name: p.name }));
      } else {
        const slug = v.slice("prompt:".length);
        const p = prompts.data?.prompts.find((x) => x.slug === slug);
        const label = p?.labels?.find((l) => l.env_id === env.id && l.label === "production");
        const got = await api.op<{ version?: PromptVersion }>("ai_prompts.get", {
          project_id: project.id,
          prompt: slug,
          ...(label?.version != null ? { version: label.version } : {}),
        });
        const ver = got.version;
        if (!ver) return;
        onLoad({ template: ver.template ?? [], model: ver.model ?? undefined, params: ver.params });
        toast.success(t("aio.loaded", { name: `${slug} v${ver.number}` }));
      }
    } catch (e) {
      toast.error(e);
    }
  };
  if (options.length === 0) return null;
  return (
    <Picker
      size="sm"
      className="w-auto min-w-0"
      label={t("aio.load")}
      placeholder={t("aio.load")}
      searchPlaceholder={t("aio.load_search")}
      options={options}
      value={null}
      onChange={(v) => void pick(v)}
    />
  );
}

function ModelColumn({
  n,
  c,
  data,
  sig,
  onModel,
  onRemove,
  onContinue,
}: {
  n: number;
  c: Col;
  data: CatalogModel["data"] | null;
  /** the editor's current filled messages and params */
  sig: string;
  onModel: (m: string) => void;
  onRemove?: () => void;
  onContinue: (text: string) => void;
}) {
  const { project, org, env } = Route.useRouteContext();
  const [dialog, setDialog] = useState<null | "score" | "dataset" | "prompt" | "preset">(null);
  const r = c.result;
  const ran = c.ran;
  const otherModel = !!ran && ran.model !== c.model.trim();
  const stale = !!r && !!ran && (otherModel || ran.sig !== sig);
  const tokens = r ? (r.usage?.input ?? 0) + (r.usage?.output ?? 0) : null;
  const model = r?.model ?? ran?.model ?? c.model;
  return (
    <Panel className="flex min-w-0 flex-col">
      <div className="flex min-w-0 items-center gap-1 border-b p-2">
        <div className="min-w-0 flex-1">
          <ModelCombobox
            size="sm"
            value={c.model}
            label={t("aio.model_n", { n })}
            placeholder={t("aio.pick_a_model")}
            recentKey={project.id}
            onChange={onModel}
          />
        </div>
        {onRemove && (
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("aio.remove_model", { n })}
            onClick={onRemove}
          >
            <X aria-hidden />
          </Button>
        )}
      </div>
      <div
        className={cn(
          "min-h-40 flex-1 px-4 py-3 transition-opacity duration-(--duration-fast) motion-reduce:transition-none",
          stale && "opacity-64",
        )}
        aria-busy={c.running || undefined}
        aria-live="polite"
      >
        {c.running && !c.text ? (
          <div className="flex flex-col gap-2" role="status" aria-label={t("aio.writing")}>
            <Skeleton className="h-3 w-11/12" />
            <Skeleton className="h-3 w-9/12" />
            <Skeleton className="h-3 w-10/12" />
          </div>
        ) : r && !r.ok ? (
          <p role="alert" className="break-words text-destructive-foreground text-body">
            <Mono copy={false}>{r.error?.code ?? "error"}</Mono> {r.error?.message}
          </p>
        ) : c.text ? (
          <p className="whitespace-pre-wrap break-words text-body">{c.text}</p>
        ) : (
          (data && <ModelFacts data={data} />) ||
          (!c.model.trim() && <QuickPicks onPick={onModel} />)
        )}
      </div>
      {r && (
        <>
          <dl className="grid grid-cols-4 gap-2 border-t px-4 py-2 text-meta">
            {(
              [
                [t("aio.latency"), fmtMs(r.latency_ms)],
                [t("aio.ttft"), fmtMs(r.ttft_ms)],
                [t("aio.tokens"), tokens ? formatNumber(tokens) : "–"],
                [t("aio.cost"), <Cost key="c" micros={r.cost_micros} />],
              ] as const
            ).map(([l, v]) => (
              <div key={l} className="flex min-w-0 flex-col">
                <dt className="truncate text-muted-foreground">{l}</dt>
                <dd className="font-medium tabular-nums">{v}</dd>
              </div>
            ))}
          </dl>
          {((r.upstream_model && r.upstream_model !== r.model) || stale) && (
            <p className="truncate px-4 pb-2 text-meta text-muted-foreground">
              {stale
                ? otherModel
                  ? t("aio.ran_on", { model })
                  : t("aio.answer_earlier")
                : t("aio.served_by", { model: r.upstream_model ?? "" })}
              {!stale && r.finish_reason && ` · ${r.finish_reason}`}
            </p>
          )}
          <div className="flex items-center gap-1 border-t p-2">
            {r.ok && (
              <Button size="xs" variant="ghost" onClick={() => onContinue(r.text ?? "")}>
                <CornerDownLeft aria-hidden />
                {t("aio.continue")}
              </Button>
            )}
            {r.request_id && (
              <Button
                size="xs"
                variant="ghost"
                render={
                  <Link
                    to="/$org/$project/$env/ai/requests/$requestId"
                    params={{
                      org: org.slug,
                      project: project.slug,
                      env: env.slug,
                      requestId: r.request_id,
                    }}
                  />
                }
              >
                <ArrowUpRight aria-hidden />
                {t("aio.open_in_log")}
              </Button>
            )}
            {r.ok && (
              <span className="ms-auto">
                <OverflowMenu size="icon-xs" label={t("aio.more_for", { model })}>
                  <MenuItem onClick={() => setDialog("score")}>{t("aio.score")}</MenuItem>
                  <MenuItem onClick={() => setDialog("dataset")}>
                    {t("aio.add_to_dataset")}
                  </MenuItem>
                  <MenuItem onClick={() => setDialog("prompt")}>{t("aio.save_as_prompt")}</MenuItem>
                  <MenuItem onClick={() => setDialog("preset")}>{t("aio.save_as_preset")}</MenuItem>
                </OverflowMenu>
              </span>
            )}
          </div>
        </>
      )}
      {r && ran && dialog === "score" && (
        <ScoreDialog r={r} messages={ran.messages} onClose={() => setDialog(null)} />
      )}
      {r && ran && dialog === "dataset" && (
        <DatasetDialog r={r} messages={ran.messages} onClose={() => setDialog(null)} />
      )}
      {r && ran && dialog === "prompt" && (
        <SavePromptDialog
          model={model}
          messages={ran.template}
          params={ran.params}
          onClose={() => setDialog(null)}
        />
      )}
      {r && ran && dialog === "preset" && (
        <SavePresetDialog
          model={model}
          system={ran.system}
          params={ran.params}
          onClose={() => setDialog(null)}
        />
      )}
    </Panel>
  );
}

/** An empty column offers the recent picks, then the project's aliases, one click each. */
function QuickPicks({ onPick }: { onPick: (model: string) => void }) {
  const { project } = Route.useRouteContext();
  const aliases = useOpQuery<{ aliases: { slug: string }[] }>(
    "ai_aliases.list",
    { project_id: project.id, limit: 200 },
    { retry: false },
  );
  const recent = readRecent(project.id);
  const picks = [
    ...recent.map((value) => ({ value, hint: t("ai.recent") })),
    ...(aliases.data?.aliases ?? [])
      .filter((a) => !recent.includes(a.slug))
      .map((a) => ({ value: a.slug, hint: t("ai.alias") })),
  ].slice(0, 5);
  if (picks.length === 0) return null;
  return (
    <ul className="-mx-2 flex flex-col" aria-label={t("aio.quick_picks")}>
      {picks.map((p) => (
        <li key={p.value}>
          <button
            type="button"
            className="flex h-7 w-full min-w-0 items-center gap-2 rounded-sm px-2 text-start outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
            onClick={() => onPick(p.value)}
          >
            <span className="min-w-0 flex-1 truncate font-mono text-mono">{p.value}</span>
            <span className="shrink-0 text-meta text-muted-foreground">{p.hint}</span>
          </button>
        </li>
      ))}
    </ul>
  );
}

/** What the catalog says about the picked model, until it answers. */
function ModelFacts({ data }: { data: CatalogModel["data"] }) {
  const facts = [
    data.context_window != null && t("aio.context_n", { n: shortTokens(data.context_window) }),
    (data.price_input != null || data.price_output != null) &&
      t("aio.per_mtok", { input: perMtok(data.price_input), output: perMtok(data.price_output) }),
  ].filter(Boolean);
  return (
    <div className="flex flex-col gap-1 text-meta text-muted-foreground">
      {data.name && <span className="font-medium text-foreground">{data.name}</span>}
      {facts.length > 0 && <span className="tabular-nums">{facts.join(" · ")}</span>}
    </div>
  );
}

function ScoreDialog({
  r,
  messages,
  onClose,
}: {
  r: PlaygroundResult;
  messages: TemplateMessage[];
  onClose: () => void;
}) {
  const { env, project } = Route.useRouteContext();
  const evals = useOpQuery<{ evaluators?: Evaluator[] }>("ai_evaluators.list", {
    project_id: project.id,
    limit: 200,
  });
  const [picked, setPicked] = useState<string[]>([]);
  const [expected, setExpected] = useState("");
  const score = useOpMutation<{
    scores?: {
      evaluator_id?: string;
      score?: number | null;
      passed?: boolean | null;
      reason?: string;
      error?: string | null;
    }[];
  }>("ai_evals.score", { onError: (e) => toast.error(e) });
  const name = (id?: string) => evals.data?.evaluators?.find((e) => e.id === id)?.name ?? id;
  const lastUser = [...messages].reverse().find((m) => m.role === "user");
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("aio.score_title", { model: r.model ?? "" })}</DialogTitle>
          <DialogDescription>{t("aio.score_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {evals.isError ? (
            <QueryError error={evals.error} className="" />
          ) : (evals.data?.evaluators ?? []).length === 0 ? (
            <p className="text-meta text-muted-foreground">{t("aio.no_evaluators")}</p>
          ) : (
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-1 font-medium text-body">{t("aio.evaluators")}</legend>
              {(evals.data?.evaluators ?? []).map((e) => (
                <Label key={e.id} className="flex font-normal items-center gap-2">
                  <Checkbox
                    checked={picked.includes(e.id)}
                    onCheckedChange={(on) =>
                      setPicked(on ? [...picked, e.id] : picked.filter((x) => x !== e.id))
                    }
                  />
                  <span>{e.name ?? e.slug}</span>
                  <span className="text-meta text-muted-foreground">{e.kind}</span>
                </Label>
              ))}
            </fieldset>
          )}
          <Field>
            <FieldLabel>
              {t("aio.expected")} <span className="text-muted-foreground">{t("aio.optional")}</span>
            </FieldLabel>
            <Textarea rows={2} value={expected} onChange={(e) => setExpected(e.target.value)} />
          </Field>
          {score.data && (
            <ul className="flex flex-col divide-y rounded-xl border">
              {(score.data.scores ?? []).map((s) => (
                <li key={s.evaluator_id} className="flex flex-col gap-0.5 px-3 py-2">
                  <span className="flex items-center gap-2">
                    <span className="flex-1 font-medium">{name(s.evaluator_id)}</span>
                    {s.error ? (
                      <StatusBadge status="error" />
                    ) : (
                      <StatusBadge
                        tone={s.passed === false ? "error" : s.passed ? "success" : "neutral"}
                        label={
                          s.score != null
                            ? s.score.toFixed(2)
                            : s.passed
                              ? t("aio.passed")
                              : t("aio.failed")
                        }
                      />
                    )}
                  </span>
                  {(s.reason || s.error) && (
                    <span className="text-meta text-muted-foreground">{s.error ?? s.reason}</span>
                  )}
                </li>
              ))}
            </ul>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("aio.close")}</DialogClose>
          <Button
            disabled={picked.length === 0}
            loading={score.isPending}
            onClick={() =>
              score.mutate({
                env_id: env.id,
                evaluators: picked,
                output: r.text ?? "",
                ...(lastUser ? { input: lastUser.content } : {}),
                ...(expected ? { expected } : {}),
              })
            }
          >
            {t("aio.score")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function DatasetDialog({
  r,
  messages,
  onClose,
}: {
  r: PlaygroundResult;
  messages: TemplateMessage[];
  onClose: () => void;
}) {
  const { project } = Route.useRouteContext();
  const sets = useOpQuery<{ datasets?: Dataset[] }>("ai_eval_datasets.list", {
    project_id: project.id,
    limit: 200,
  });
  const [dataset, setDataset] = useState("");
  const [asExpected, setAsExpected] = useState(true);
  const add = useOpMutation("ai_eval_datasets.add_items", {
    onSuccess: () => {
      toast.success(t("aio.added_to_dataset"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  const options = (sets.data?.datasets ?? []).map((d) => ({
    value: d.slug,
    label: d.name ?? d.slug,
  }));
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{t("aio.add_to_dataset")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {options.length === 0 ? (
            <p className="text-meta text-muted-foreground">{t("aio.no_datasets")}</p>
          ) : (
            <Choice
              label={t("aio.dataset")}
              value={dataset || options[0].value}
              options={options}
              onChange={setDataset}
              className="w-full"
            />
          )}
          <Label className="flex font-normal items-center gap-2">
            <Checkbox checked={asExpected} onCheckedChange={(v) => setAsExpected(!!v)} />
            {t("aio.output_as_expected")}
          </Label>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={options.length === 0}
            loading={add.isPending}
            onClick={() =>
              add.mutate({
                project_id: project.id,
                dataset: dataset || options[0].value,
                items: [
                  {
                    messages,
                    ...(asExpected ? { expected: r.text ?? "" } : {}),
                    metadata: { source_model: r.model },
                  },
                ],
              })
            }
          >
            {t("aio.add")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function SavePromptDialog({
  model,
  messages,
  params,
  onClose,
}: {
  model: string;
  messages: TemplateMessage[];
  params: Record<string, unknown>;
  onClose: () => void;
}) {
  const { project } = Route.useRouteContext();
  const prompts = useOpQuery<{ prompts?: Prompt[] }>("ai_prompts.list", {
    project_id: project.id,
    limit: 200,
  });
  const [slug, setSlug] = useState("");
  const save = useOpMutation<{ number?: number; warnings?: string[] }>(
    "ai_prompts.create_version",
    {
      onSuccess: (v) => {
        toast.success(t("aio.version_saved", { n: v.number ?? 0 }), v.warnings?.join(" · "));
        onClose();
      },
      onError: (e) => toast.error(e),
    },
  );
  const options = (prompts.data?.prompts ?? []).map((p) => ({ value: p.slug, label: p.slug }));
  const chosen = slug || options[0]?.value;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{t("aio.save_as_prompt")}</DialogTitle>
          <DialogDescription>{t("aio.save_as_prompt_body", { model })}</DialogDescription>
        </DialogHeader>
        <DialogPanel>
          {options.length === 0 ? (
            <p className="text-meta text-muted-foreground">{t("aio.prompts_empty")}</p>
          ) : (
            <Choice
              label={t("aio.prompt")}
              value={chosen ?? ""}
              options={options}
              onChange={setSlug}
              className="w-full"
            />
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!chosen}
            loading={save.isPending}
            onClick={() =>
              chosen &&
              save.mutate({
                project_id: project.id,
                prompt: chosen,
                model,
                template: messages,
                ...(Object.keys(params).length ? { params } : {}),
              })
            }
          >
            {t("aio.save_version")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

/** A new request preset, or the next version of one, from this model, system message and parameters (04 §25.1). */
function SavePresetDialog({
  model,
  system,
  params,
  onClose,
}: {
  model: string;
  system: string;
  params: Record<string, unknown>;
  onClose: () => void;
}) {
  const { project } = Route.useRouteContext();
  const presets = useOpQuery<{ presets?: Preset[] }>("ai_presets.list", {
    project_id: project.id,
    limit: 200,
  });
  const [target, setTarget] = useState("new");
  const [name, setName] = useState("");
  const done = (p: Preset) => {
    toast.success(t("aio.preset_saved", { name: p.name }));
    onClose();
  };
  const create = useOpMutation<Preset>("ai_presets.create", {
    onSuccess: done,
    onError: (e) => toast.error(e),
  });
  const update = useOpMutation<Preset>("ai_presets.update", {
    onSuccess: done,
    onError: (e) => toast.error(e),
  });
  const template = {
    model,
    ...(system.trim() ? { system } : {}),
    ...(Object.keys(params).length ? { params } : {}),
  };
  const isNew = target === "new";
  const nameBad = isNew && name !== "" && !PRESET_NAME.test(name);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{t("aio.save_as_preset")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Choice
            label={t("aio.preset")}
            value={target}
            className="w-full"
            options={[
              { value: "new", label: t("aio.preset_new") },
              ...(presets.data?.presets ?? []).map((p) => ({
                value: p.id,
                label: t("aio.preset_version_of", { name: p.name }),
              })),
            ]}
            onChange={setTarget}
          />
          {isNew && (
            <Field>
              <FieldLabel>{t("ai.name")}</FieldLabel>
              <Input
                autoFocus
                className="font-mono"
                value={name}
                aria-invalid={nameBad || undefined}
                onChange={(e) => setName(e.target.value)}
              />
              {nameBad && (
                <FieldDescription className="text-destructive-foreground">
                  {t("aio.preset_name_bad")}
                </FieldDescription>
              )}
            </Field>
          )}
          <dl className="flex flex-col gap-1 text-meta">
            <div className="flex gap-2">
              <dt className="w-20 shrink-0 text-muted-foreground">{t("aio.model")}</dt>
              <dd className="min-w-0 truncate font-mono text-mono">{model}</dd>
            </div>
            {Object.keys(params).length > 0 && (
              <div className="flex gap-2">
                <dt className="w-20 shrink-0 text-muted-foreground">{t("aio.parameters")}</dt>
                <dd className="min-w-0 truncate font-mono text-mono">
                  {Object.keys(params).join(", ")}
                </dd>
              </div>
            )}
          </dl>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={isNew ? !PRESET_NAME.test(name) : false}
            loading={create.isPending || update.isPending}
            onClick={() =>
              isNew
                ? create.mutate({ project_id: project.id, name, ...template })
                : update.mutate({ project_id: project.id, preset: target, ...template })
            }
          >
            {t("aio.save")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

const DECIDE_MODES = ["classify", "boolean", "pickModel"] as const;

function Decide() {
  const { env } = Route.useRouteContext();
  const [mode, setMode] = useState<(typeof DECIDE_MODES)[number]>("classify");
  const [question, setQuestion] = useState("");
  const [input, setInput] = useState("");
  const [options, setOptions] = useState<string[]>(["", ""]);
  const decide = useOpMutation<{ choice?: unknown; confidence?: number | null; status?: string }>(
    "ai_decide.run",
    { onError: (e) => toast.error(e) },
  );
  const opts = options.map((o) => o.trim()).filter(Boolean);
  const ready = !!question.trim() && (mode === "boolean" || opts.length >= 2);
  return (
    <div className="grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
      <form
        className="flex max-w-[640px] flex-col gap-4"
        onSubmit={(e) => {
          e.preventDefault();
          if (!ready) return;
          decide.mutate({
            env_id: env.id,
            mode,
            question,
            ...(input.trim() ? { input } : {}),
            ...(mode === "classify"
              ? { labels: opts }
              : mode === "pickModel"
                ? { candidates: opts }
                : {}),
          });
        }}
      >
        <Panel className="flex flex-col gap-4 p-4">
          <Field>
            <FieldLabel>{t("aio.decide_mode")}</FieldLabel>
            <Choice
              label={t("aio.decide_mode")}
              value={mode}
              options={DECIDE_MODES.map((m) => ({ value: m, label: t(`aio.decide_${m}`) }))}
              onChange={(m) => setMode(m as (typeof DECIDE_MODES)[number])}
            />
          </Field>
          <Field>
            <FieldLabel>{t("aio.question")}</FieldLabel>
            <Input value={question} onChange={(e) => setQuestion(e.target.value)} />
          </Field>
          <Field>
            <FieldLabel>
              {t("aio.decide_input")}{" "}
              <span className="text-muted-foreground">{t("aio.optional")}</span>
            </FieldLabel>
            <Textarea rows={4} value={input} onChange={(e) => setInput(e.target.value)} />
          </Field>
          {mode !== "boolean" && (
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-1 font-medium text-body">
                {mode === "classify" ? t("aio.labels") : t("aio.candidates")}
              </legend>
              {options.map((o, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: option slots are positional
                <div key={i} className="flex items-center gap-2">
                  <Input
                    size="sm"
                    value={o}
                    aria-label={t("aio.option_n", { n: i + 1 })}
                    onChange={(e) =>
                      setOptions(options.map((x, j) => (j === i ? e.target.value : x)))
                    }
                  />
                  {options.length > 2 && (
                    <Button
                      type="button"
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("aio.remove_option", { n: i + 1 })}
                      onClick={() => setOptions(options.filter((_, j) => j !== i))}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </div>
              ))}
              <Button
                type="button"
                size="sm"
                variant="ghost"
                className="self-start"
                onClick={() => setOptions([...options, ""])}
              >
                <Plus aria-hidden />
                {t("aio.add_option")}
              </Button>
            </fieldset>
          )}
        </Panel>
        <Button type="submit" className="self-start" disabled={!ready} loading={decide.isPending}>
          <Play aria-hidden />
          {t("aio.decide_run")}
        </Button>
      </form>
      <Panel className="flex flex-col gap-3 self-start p-4">
        <h2 className="text-section">{t("aio.decision")}</h2>
        {decide.data ? (
          <>
            <StatusBadge status={decide.data.status} />
            <p className="break-words text-kpi">{String(decide.data.choice ?? "—")}</p>
            {decide.data.confidence != null && (
              <div className="flex flex-col gap-1">
                <span className="text-meta text-muted-foreground">
                  {t("aio.confidence", { n: Math.round(decide.data.confidence * 100) })}
                </span>
                <span className="h-1.5 overflow-hidden rounded-full bg-muted" aria-hidden>
                  <span
                    className="block h-full bg-brand"
                    style={{ width: `${decide.data.confidence * 100}%` }}
                  />
                </span>
              </div>
            )}
          </>
        ) : (
          <p className="text-meta text-muted-foreground">{t("aio.decision_empty")}</p>
        )}
      </Panel>
    </div>
  );
}
