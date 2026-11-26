// AI playground (08 §2.5 `/ai/playground` [added], 04 §18.2, #83/#144/#168): two modes in `?mode=`.
// - compare: 1–4 targets (aliases or `<provider>/<model>`) side by side on the same messages or a managed prompt
//   (ai_playground.run); each result shows status, text, latency, tokens and cost, can be scored with evaluators
//   (ai_evals.score), added to a dataset (ai_eval_datasets.add_items) or saved as the next version of a prompt
//   (ai_prompts.create_version);
// - decide: a smartDecide form (classify, boolean, pickModel) on ai_decide.run, showing the choice and confidence.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { FlaskConical, Play, Plus, Save, Trash2, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Cost, Mono } from "@/components/ai-obs/parts";
import { Choice } from "@/components/data/parts";
import { Page, PageHeader, Panel } from "@/components/page";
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
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import {
  cleanTargets,
  type Dataset,
  type Evaluator,
  fmtMs,
  type PlaygroundResult,
  type Prompt,
  type TemplateMessage,
} from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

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
      <PageHeader title={t("aio.playground_title")} description={t("aio.playground_body")} />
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

function Compare() {
  const { env } = Route.useRouteContext();
  const [targets, setTargets] = useState<string[]>(["", ""]);
  const [system, setSystem] = useState("");
  const [user, setUser] = useState("");
  const [temperature, setTemperature] = useState("");
  const [maxTokens, setMaxTokens] = useState("");
  const [source, setSource] = useState<"messages" | "prompt">("messages");
  const [promptSlug, setPromptSlug] = useState("");
  const [label, setLabel] = useState("production");
  const [vars, setVars] = useState("");
  const run = useOpMutation<{ results?: PlaygroundResult[]; run_id?: string }>(
    "ai_playground.run",
    {
      onError: (e) => toast.error(e),
    },
  );
  const clean = cleanTargets(targets);
  const messages: TemplateMessage[] = [
    ...(system.trim() ? [{ role: "system", content: system }] : []),
    { role: "user", content: user },
  ];
  let variables: Record<string, unknown> = {};
  let varsBad = false;
  if (vars.trim())
    try {
      const parsed: unknown = JSON.parse(vars);
      // the prompt's variables are an object of names; `[]` or `"x"` would only fail on the server
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed))
        variables = parsed as Record<string, unknown>;
      else varsBad = true;
    } catch {
      varsBad = true;
    }
  const temp = temperature.trim() === "" ? undefined : Number(temperature);
  const max = maxTokens.trim() === "" ? undefined : Number(maxTokens);
  const paramsBad =
    (temp !== undefined && (Number.isNaN(temp) || temp < 0 || temp > 2)) ||
    (max !== undefined && (!Number.isInteger(max) || max < 1));
  const ready =
    clean.length > 0 &&
    !paramsBad &&
    (source === "messages" ? !!user.trim() : !!promptSlug.trim() && !varsBad);

  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!ready) return;
    const params = {
      ...(temp !== undefined ? { temperature: temp } : {}),
      ...(max !== undefined ? { max_tokens: max } : {}),
    };
    run.mutate({
      env_id: env.id,
      targets: clean,
      ...(source === "messages"
        ? { messages }
        : { prompt: { slug: promptSlug.trim(), label, variables } }),
      ...(Object.keys(params).length ? { params } : {}),
    });
  };

  return (
    <div className="grid min-w-0 gap-6 xl:grid-cols-[380px_minmax(0,1fr)]">
      <form onSubmit={submit} className="flex min-w-0 flex-col gap-4">
        <Panel className="flex flex-col gap-4 p-4">
          <div className="flex items-center justify-between gap-2">
            <h2 className="text-section">{t("aio.targets")}</h2>
            <span className="text-meta text-muted-foreground tabular-nums">{clean.length}/4</span>
          </div>
          {targets.map((x, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: target slots are positional
            <div key={i} className="flex items-center gap-2">
              <Input
                size="sm"
                value={x}
                aria-label={t("aio.target_n", { n: i + 1 })}
                placeholder={i === 0 ? "chat-fast" : "openai/gpt-4o-mini"}
                className="font-mono text-mono"
                onChange={(e) => setTargets(targets.map((y, j) => (j === i ? e.target.value : y)))}
              />
              {targets.length > 1 && (
                <Button
                  type="button"
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("aio.remove_target", { n: i + 1 })}
                  onClick={() => setTargets(targets.filter((_, j) => j !== i))}
                >
                  <X aria-hidden />
                </Button>
              )}
            </div>
          ))}
          {targets.length < 4 && (
            <Button
              type="button"
              size="sm"
              variant="ghost"
              className="self-start"
              onClick={() => setTargets([...targets, ""])}
            >
              <Plus aria-hidden />
              {t("aio.add_target")}
            </Button>
          )}
        </Panel>
        <Panel className="flex flex-col gap-4 p-4">
          <div className="flex items-center justify-between gap-2">
            <h2 className="text-section">{t("aio.input")}</h2>
            <Choice
              label={t("aio.source")}
              value={source}
              options={[
                { value: "messages", label: t("aio.source_messages") },
                { value: "prompt", label: t("aio.source_prompt") },
              ]}
              onChange={(v) => setSource(v as "messages" | "prompt")}
            />
          </div>
          {source === "messages" ? (
            <>
              <Field>
                <FieldLabel>
                  {t("aio.system_message")}{" "}
                  <span className="text-muted-foreground">{t("aio.optional")}</span>
                </FieldLabel>
                <Textarea rows={3} value={system} onChange={(e) => setSystem(e.target.value)} />
              </Field>
              <Field>
                <FieldLabel>{t("aio.user_message")}</FieldLabel>
                <Textarea rows={5} value={user} onChange={(e) => setUser(e.target.value)} />
              </Field>
            </>
          ) : (
            <>
              <div className="grid grid-cols-2 gap-3">
                <Field>
                  <FieldLabel>{t("aio.prompt")}</FieldLabel>
                  <Input
                    size="sm"
                    value={promptSlug}
                    onChange={(e) => setPromptSlug(e.target.value)}
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("aio.label")}</FieldLabel>
                  <Input size="sm" value={label} onChange={(e) => setLabel(e.target.value)} />
                </Field>
              </div>
              <Field>
                <FieldLabel>{t("aio.variables_json")}</FieldLabel>
                <Textarea
                  rows={3}
                  className="font-mono text-mono"
                  value={vars}
                  placeholder='{"question": "…"}'
                  aria-invalid={varsBad || undefined}
                  onChange={(e) => setVars(e.target.value)}
                />
                {varsBad && (
                  <FieldDescription className="text-destructive-foreground">
                    {t("aio.variables_object")}
                  </FieldDescription>
                )}
              </Field>
            </>
          )}
          <div className="grid grid-cols-2 gap-3">
            <Field>
              <FieldLabel>{t("aio.temperature")}</FieldLabel>
              <Input
                size="sm"
                inputMode="decimal"
                value={temperature}
                aria-invalid={(temp !== undefined && paramsBad) || undefined}
                onChange={(e) => setTemperature(e.target.value)}
              />
            </Field>
            <Field>
              <FieldLabel>{t("aio.max_tokens")}</FieldLabel>
              <Input
                size="sm"
                inputMode="numeric"
                value={maxTokens}
                aria-invalid={(max !== undefined && paramsBad) || undefined}
                onChange={(e) => setMaxTokens(e.target.value)}
              />
            </Field>
          </div>
          {paramsBad && (
            <p className="text-destructive-foreground text-meta">{t("aio.override_invalid")}</p>
          )}
        </Panel>
        <Button type="submit" loading={run.isPending} disabled={!ready} className="self-start">
          <Play aria-hidden />
          {clean.length ? t("aio.run", { n: clean.length }) : t("aio.run_col")}
        </Button>
      </form>
      <section aria-label={t("aio.results")} className="flex min-w-0 flex-col gap-3">
        {run.isError ? (
          <QueryError error={run.error} className="" />
        ) : !run.data ? (
          <Panel className="flex h-full min-h-64 items-center justify-center">
            <EmptyState
              icon={<FlaskConical aria-hidden />}
              title={t("aio.playground_empty")}
              description={t("aio.playground_empty_body")}
            />
          </Panel>
        ) : (
          <div
            className="grid min-w-0 gap-3"
            style={{
              gridTemplateColumns: `repeat(auto-fit, minmax(min(100%, 16rem), 1fr))`,
            }}
          >
            {(run.data.results ?? []).map((r, i) => (
              <ResultCard
                // biome-ignore lint/suspicious/noArrayIndexKey: results follow the targets' order
                key={i}
                r={r}
                messages={source === "messages" ? messages : null}
              />
            ))}
          </div>
        )}
      </section>
    </div>
  );
}

function ResultCard({ r, messages }: { r: PlaygroundResult; messages: TemplateMessage[] | null }) {
  const [dialog, setDialog] = useState<null | "score" | "dataset" | "save">(null);
  const tokens =
    (r.usage?.input ?? r.usage?.prompt_tokens ?? 0) +
    (r.usage?.output ?? r.usage?.completion_tokens ?? 0);
  return (
    <Panel className="flex min-w-0 flex-col">
      <div className="flex min-w-0 items-center gap-2 border-b px-4 py-3">
        <Mono className="min-w-0 flex-1 font-medium">{r.model}</Mono>
        <StatusBadge
          status={r.ok ? "ok" : "error"}
          title={r.status ? `HTTP ${r.status}` : undefined}
        />
      </div>
      <div className="min-h-32 flex-1 px-4 py-3">
        {r.ok ? (
          <p className="whitespace-pre-wrap break-words text-body">{r.text ?? ""}</p>
        ) : (
          <p className="break-words text-destructive-foreground text-body">
            <Mono>{r.error?.code ?? "error"}</Mono> {r.error?.message}
          </p>
        )}
      </div>
      <dl className="grid grid-cols-3 gap-2 border-t px-4 py-2 text-meta">
        {(
          [
            [t("aio.latency"), fmtMs(r.latency_ms)],
            [t("aio.tokens"), formatNumber(tokens)],
            [t("aio.cost"), <Cost key="c" micros={r.cost_micros} />],
          ] as const
        ).map(([l, v]) => (
          <div key={l} className="flex min-w-0 flex-col">
            <dt className="text-muted-foreground">{l}</dt>
            <dd className="font-medium tabular-nums">{v}</dd>
          </div>
        ))}
      </dl>
      {r.upstream_model && r.upstream_model !== r.model && (
        <p className="px-4 pb-2 text-meta text-muted-foreground">
          {t("aio.served_by", { model: r.upstream_model })}
          {r.finish_reason && ` · ${r.finish_reason}`}
        </p>
      )}
      {r.ok && (
        <div className="flex flex-wrap gap-1 border-t p-2">
          <Button size="xs" variant="ghost" onClick={() => setDialog("score")}>
            {t("aio.score")}
          </Button>
          {messages && (
            <Button size="xs" variant="ghost" onClick={() => setDialog("dataset")}>
              {t("aio.add_to_dataset")}
            </Button>
          )}
          {messages && (
            <Button size="xs" variant="ghost" onClick={() => setDialog("save")}>
              <Save aria-hidden />
              {t("aio.save_as_prompt")}
            </Button>
          )}
        </div>
      )}
      {dialog === "score" && (
        <ScoreDialog r={r} messages={messages} onClose={() => setDialog(null)} />
      )}
      {dialog === "dataset" && messages && (
        <DatasetDialog r={r} messages={messages} onClose={() => setDialog(null)} />
      )}
      {dialog === "save" && messages && (
        <SavePromptDialog
          model={r.model ?? ""}
          messages={messages}
          onClose={() => setDialog(null)}
        />
      )}
    </Panel>
  );
}

function ScoreDialog({
  r,
  messages,
  onClose,
}: {
  r: PlaygroundResult;
  messages: TemplateMessage[] | null;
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
                ...(messages ? { input: messages.at(-1)?.content ?? "" } : {}),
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
          <DialogDescription>{t("aio.add_to_dataset_body")}</DialogDescription>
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
  onClose,
}: {
  model: string;
  messages: TemplateMessage[];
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
              save.mutate({ project_id: project.id, prompt: chosen, model, template: messages })
            }
          >
            {t("aio.save_version")}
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
