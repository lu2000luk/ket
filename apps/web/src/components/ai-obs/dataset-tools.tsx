// The eval dataset page's tools (04 §15.3, owner item 3g): import from Hugging Face (preview, the column mapping,
// first rows or a random sample, a token from a project secret), preprocess with a deployed script's
// dataset.preprocess hook (dry-run diff, apply into a new dataset) or the scratchpad, and the external preprocess
// (download, example code, upload of the result as a new dataset).
import { useNavigate } from "@tanstack/react-router";
import { Database, Download, FileUp, Sparkles, Upload } from "lucide-react";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { useAgent } from "@/components/agent/panel";
import { CodeBlock } from "@/components/ai-obs/parts";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { EmptyState } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import type { Dataset } from "@/lib/ai-obs";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatBytes } from "@/lib/crashes";
import {
  badJsonlLine,
  cellText,
  changedSpan,
  type DatasetEntry,
  type DiffRow,
  diffCounts,
  diffRows,
  EXAMPLE_LANGS,
  type ExampleLang,
  entryInput,
  example,
  type HfPreview,
  jsonlChunks,
  MAX_IMPORT_BYTES,
  mappingOf,
  mappingOk,
  nextSlug,
  setUse,
  USES,
  type Use,
  usesOf,
} from "@/lib/datasets";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { SCRATCH_PERMISSION } from "@/lib/scratchpad";
import { can, type MeEnv, type MeProject } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

type Scope = { project: MeProject; env: MeEnv; dataset: Dataset; envBase: string };

/** "Import" as one control: a CSV/JSONL file or a Hugging Face dataset. */
export function ImportMenu({
  onFile,
  onHf,
  size,
  disabled,
}: {
  onFile: () => void;
  onHf: () => void;
  size?: "sm" | "default";
  disabled?: boolean;
}) {
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" size={size} disabled={disabled} />}>
        <Upload aria-hidden />
        {t("aio.import")}
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={onFile}>
          <FileUp aria-hidden />
          {t("aio.ds_import_file")}
        </MenuItem>
        <MenuItem onClick={onHf}>
          <Database aria-hidden />
          {t("aio.ds_import_hf")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}

function AskAgent({ text, scope }: { text: string; scope: Scope }) {
  const agent = useAgent();
  if (!agent) return null;
  return (
    <Button
      variant="ghost"
      className="sm:me-auto"
      onClick={() =>
        agent.ask({
          text,
          context: {
            route: `/ai/evals/datasets/${scope.dataset.id}`,
            entity_type: "dataset",
            entity_id: scope.dataset.id,
          },
        })
      }
    >
      <Sparkles aria-hidden />
      {t("aio.ds_ask_agent")}
    </Button>
  );
}

function Step({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="flex flex-col gap-3">
      <h3 className="font-medium text-body">{title}</h3>
      {children}
    </section>
  );
}

// --- Hugging Face import ----------------------------------------------------------------------------------------

export function HfImportDialog({ scope, onClose }: { scope: Scope; onClose: () => void }) {
  const { project, env, dataset } = scope;
  const [hfId, setHfId] = useState("");
  const [token, setToken] = useState<string | null>(null);
  const [preview, setPreview] = useState<HfPreview | null>(null);
  const [uses, setUses] = useState<Record<string, Use>>({});
  const [sample, setSample] = useState<"first" | "random">("first");
  const [limit, setLimit] = useState("1000");
  const [offset, setOffset] = useState("");
  const [seed, setSeed] = useState("");
  const load = useOpMutation<HfPreview>("ai_eval_datasets.hf_preview", {
    onSuccess: (p) => {
      setPreview(p);
      setUses(
        usesOf(
          p.features.map((f) => f.name),
          p.mapping,
        ),
      );
      if (p.num_rows != null) setLimit(String(Math.min(1000, p.num_rows)));
    },
    onError: (e) => toast.error(e),
  });
  const run = useOpMutation("ai_eval_datasets.hf_import", {
    onSuccess: () => {
      toast.success(t("aio.ds_import_started"));
      onClose();
    },
    onError: (e) => toast.error(e),
  });
  const fetchPreview = (config?: string, split?: string) =>
    load.mutate({
      env_id: env.id,
      hf_dataset: hfId.trim(),
      ...(config ? { config } : {}),
      ...(split ? { split } : {}),
      ...(token ? { token_secret: token } : {}),
    });
  const mapping = mappingOf(uses);
  const n = Number(limit);
  const limitOk = Number.isInteger(n) && n >= 1 && n <= 10_000;
  const splits = preview?.splits ?? [];
  const pairs = splits.map((s) => `${s.config}/${s.split}`);

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("aio.ds_import_hf")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-6">
          <form
            className="flex flex-col gap-3"
            onSubmit={(e) => {
              e.preventDefault();
              if (hfId.trim()) fetchPreview();
            }}
          >
            <div className="flex items-end gap-2">
              <Field className="flex-1">
                <FieldLabel>{t("aio.ds_hf_dataset")}</FieldLabel>
                <Input
                  autoFocus
                  value={hfId}
                  placeholder="openai/gsm8k"
                  className="font-mono"
                  onChange={(e) => {
                    setHfId(e.target.value);
                    setPreview(null);
                  }}
                />
              </Field>
              <Button
                type="submit"
                variant="outline"
                disabled={!hfId.trim()}
                loading={load.isPending}
              >
                {t("aio.ds_load")}
              </Button>
            </div>
            {/* the server needs secrets:read to send a secret's value to Hugging Face */}
            {can(project, "secrets:read") && (
              <OptionalFields>
                <OptionalField label={t("aio.ds_token")} set={!!token}>
                  <TokenField
                    project={project}
                    env={env}
                    value={token}
                    onChange={(v) => {
                      setToken(v);
                      setPreview(null);
                    }}
                  />
                </OptionalField>
              </OptionalFields>
            )}
          </form>

          {preview && (
            <>
              <Step title={t("aio.ds_columns")}>
                <div className="flex flex-wrap items-center gap-x-3 gap-y-2 text-meta text-muted-foreground">
                  {pairs.length > 1 ? (
                    <Choice
                      size="sm"
                      label={t("aio.ds_split")}
                      value={`${preview.config}/${preview.split}`}
                      options={pairs.map((p) => ({ value: p, label: p }))}
                      onChange={(v) => {
                        const [c, s] = v.split("/");
                        fetchPreview(c, s);
                      }}
                    />
                  ) : (
                    <span className="font-mono">{`${preview.config}/${preview.split}`}</span>
                  )}
                  {preview.num_rows != null && (
                    <span className="tabular-nums">
                      {t("aio.ds_n_rows", { n: formatNumber(preview.num_rows) })}
                    </span>
                  )}
                  {!preview.public && <span>{t("aio.ds_private")}</span>}
                </div>
                <ul className="divide-y rounded-lg border" aria-label={t("aio.ds_columns")}>
                  {preview.features.map((f) => (
                    <li key={f.name} className="flex min-h-10 items-center gap-3 px-3 py-1.5">
                      <div className="flex w-40 min-w-0 shrink-0 flex-col">
                        <span className="truncate font-mono text-mono">{f.name}</span>
                        <span className="text-micro text-muted-foreground">{f.type}</span>
                      </div>
                      <span
                        className="min-w-0 flex-1 truncate text-meta text-muted-foreground"
                        title={cellText(preview.rows[0]?.[f.name], 2000)}
                      >
                        {cellText(preview.rows[0]?.[f.name]) || "—"}
                      </span>
                      <Choice
                        size="sm"
                        className="w-32"
                        label={t("aio.ds_use_of", { column: f.name })}
                        value={uses[f.name] ?? "ignore"}
                        options={USES.map((u) => ({
                          value: u,
                          label: t(`aio.ds_use_${u}` as MessageKey),
                        }))}
                        onChange={(v) => setUses(setUse(uses, f.name, v as Use))}
                      />
                    </li>
                  ))}
                </ul>
                {!mappingOk(mapping) && (
                  <p className="text-destructive-foreground text-meta">
                    {t("aio.ds_mapping_needed")}
                  </p>
                )}
              </Step>
              <Step title={t("aio.ds_rows")}>
                <div className="flex flex-wrap items-end gap-3">
                  <SegmentedControl role="group" aria-label={t("aio.ds_rows")}>
                    {(["first", "random"] as const).map((v) => (
                      <SegmentedControlItem
                        key={v}
                        aria-pressed={sample === v}
                        data-pressed={sample === v ? "" : undefined}
                        onClick={() => setSample(v)}
                      >
                        {t(v === "first" ? "aio.ds_first_rows" : "aio.ds_random_sample")}
                      </SegmentedControlItem>
                    ))}
                  </SegmentedControl>
                  <Input
                    type="number"
                    min={1}
                    max={10_000}
                    aria-label={t("aio.ds_row_count")}
                    aria-invalid={!limitOk}
                    className="w-28 tabular-nums"
                    value={limit}
                    onChange={(e) => setLimit(e.target.value)}
                  />
                </div>
                <OptionalFields>
                  <OptionalField label={t("aio.ds_offset")} set={!!offset}>
                    <Field>
                      <FieldLabel>{t("aio.ds_offset")}</FieldLabel>
                      <Input
                        type="number"
                        min={0}
                        className="w-32 tabular-nums"
                        value={offset}
                        placeholder="0"
                        onChange={(e) => setOffset(e.target.value)}
                      />
                    </Field>
                  </OptionalField>
                  {sample === "random" && (
                    <OptionalField label={t("aio.ds_seed")} set={!!seed}>
                      <Field>
                        <FieldLabel>{t("aio.ds_seed")}</FieldLabel>
                        <Input
                          type="number"
                          min={0}
                          className="w-40 tabular-nums"
                          value={seed}
                          onChange={(e) => setSeed(e.target.value)}
                        />
                        <FieldDescription>{t("aio.ds_seed_hint")}</FieldDescription>
                      </Field>
                    </OptionalField>
                  )}
                </OptionalFields>
              </Step>
            </>
          )}
        </DialogPanel>
        <DialogFooter>
          <AskAgent
            scope={scope}
            text={t("aio.ds_agent_map", {
              hf: hfId.trim() || "…",
              dataset: dataset.slug,
            })}
          />
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!preview || !mappingOk(mapping) || !limitOk}
            loading={run.isPending}
            onClick={() =>
              preview &&
              run.mutate({
                env_id: env.id,
                dataset: dataset.id,
                hf_dataset: preview.hf_dataset,
                config: preview.config,
                split: preview.split,
                mapping,
                limit: n,
                sample,
                ...(offset ? { offset: Number(offset) } : {}),
                ...(sample === "random" && seed ? { seed: Number(seed) } : {}),
                ...(token ? { token_secret: token } : {}),
              })
            }
          >
            {t("aio.ds_import_n", { n: limitOk ? formatNumber(n) : "…" })}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

/** A project secret holding the token (this environment's value), or a new one saved to the vault. */
function TokenField({
  project,
  env,
  value,
  onChange,
}: {
  project: MeProject;
  env: MeEnv;
  value: string | null;
  onChange: (v: string | null) => void;
}) {
  const secrets = useOpQuery<{ secrets: { name: string }[] }>("secrets.list", {
    project_id: project.id,
    limit: 200,
  });
  const [adding, setAdding] = useState(false);
  const [name, setName] = useState("HF_TOKEN");
  const [secret, setSecret] = useState("");
  const create = useOpMutation("secrets.create", {
    onSuccess: () => {
      onChange(name);
      setAdding(false);
      setSecret("");
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Field>
      <FieldLabel>{t("aio.ds_token")}</FieldLabel>
      {adding ? (
        <div className="flex flex-wrap items-center gap-2">
          <Input
            aria-label={t("aio.ds_secret_name")}
            className="w-40 font-mono"
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
          <Input
            type="password"
            autoComplete="off"
            aria-label={t("aio.ds_token_value")}
            placeholder="hf_…"
            className="min-w-48 flex-1 font-mono"
            value={secret}
            onChange={(e) => setSecret(e.target.value)}
          />
          <Button
            variant="outline"
            disabled={!name.trim() || !secret.trim()}
            loading={create.isPending}
            onClick={() =>
              create.mutate({
                project_id: project.id,
                name: name.trim(),
                values: { [env.id]: secret.trim() },
              })
            }
          >
            {t("aio.ds_save_token")}
          </Button>
        </div>
      ) : (
        <div className="flex flex-wrap items-center gap-2">
          <Picker
            className="w-56"
            label={t("aio.ds_token")}
            placeholder={t("aio.ds_pick_secret")}
            value={value}
            onChange={onChange}
            options={(secrets.data?.secrets ?? []).map((s) => ({ value: s.name, label: s.name }))}
          />
          {can(project, "secrets:write") && (
            <Button variant="ghost" onClick={() => setAdding(true)}>
              {t("aio.ds_new_token")}
            </Button>
          )}
        </div>
      )}
      <FieldDescription>{t("aio.ds_token_hint", { env: env.name })}</FieldDescription>
    </Field>
  );
}

// --- preprocess ---------------------------------------------------------------------------------------------------

interface Handlers {
  hooks: { hook: string; handlers: { script: string }[] }[];
}

export function PreprocessDialog({ scope, onClose }: { scope: Scope; onClose: () => void }) {
  const { project, env, dataset, envBase } = scope;
  const navigate = useNavigate();
  const readScripts = can(project, "scripts:read");
  const handlers = useOpQuery<Handlers>(
    "script_handlers.list",
    { env_id: env.id },
    { enabled: readScripts },
  );
  const scripts = useMemo(
    () => [
      ...new Set(
        (handlers.data?.hooks ?? [])
          .filter((h) => h.hook === "dataset.preprocess")
          .flatMap((h) => h.handlers.map((x) => x.script)),
      ),
    ],
    [handlers.data],
  );
  const [source, setSource] = useState<"script" | "scratchpad">("script");
  const [script, setScript] = useState<string | null>(null);
  const [batch, setBatch] = useState("50");
  const [target, setTarget] = useState("");
  const [diff, setDiff] = useState<DiffRow[] | null>(null);
  useEffect(() => {
    if (!script && scripts.length > 0) setScript(scripts[0]);
  }, [script, scripts]);
  const b = Number(batch);
  const batchOk = Number.isInteger(b) && b >= 1 && b <= 200;
  const input = { env_id: env.id, dataset: dataset.id, script: script ?? "", batch_size: b };
  const dry = useOpMutation<{ before: DatasetEntry[]; after: DatasetEntry[] }>(
    "ai_eval_datasets.preprocess",
    { onSuccess: (r) => setDiff(diffRows(r.before, r.after)), onError: (e) => toast.error(e) },
  );
  const apply = useOpMutation<{ dataset: Dataset }>("ai_eval_datasets.preprocess", {
    onSuccess: (r) => {
      toast.success(t("aio.ds_preprocess_started", { slug: r.dataset.slug }));
      onClose();
      void navigate({ href: `${envBase}/ai/evals/datasets/${r.dataset.id}` });
    },
    onError: (e) => toast.error(e),
  });
  const scratch = `${envBase}/scratchpad?kind=dataset&id=${encodeURIComponent(dataset.id)}`;
  const canScratch = can(project, SCRATCH_PERMISSION);

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("aio.ds_preprocess")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-6">
          <SegmentedControl role="group" aria-label={t("aio.ds_source")}>
            {(["script", "scratchpad"] as const).map((v) => (
              <SegmentedControlItem
                key={v}
                aria-pressed={source === v}
                data-pressed={source === v ? "" : undefined}
                onClick={() => setSource(v)}
              >
                {t(v === "script" ? "aio.ds_deployed_script" : "aio.ds_scratchpad")}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>

          {source === "scratchpad" ? (
            <div className="flex flex-col items-start gap-3">
              <p className="text-body text-muted-foreground">{t("aio.ds_scratch_line")}</p>
              <Button
                variant="outline"
                disabled={!canScratch}
                onClick={() => {
                  onClose();
                  void navigate({ href: scratch });
                }}
              >
                {t("aio.ds_open_scratchpad")}
              </Button>
            </div>
          ) : readScripts && handlers.isSuccess && scripts.length === 0 ? (
            <EmptyState
              level={2}
              title={t("aio.ds_no_handler")}
              action={
                canScratch ? (
                  <Button size="sm" variant="outline" onClick={() => setSource("scratchpad")}>
                    {t("aio.ds_write_in_scratchpad")}
                  </Button>
                ) : undefined
              }
            />
          ) : (
            <>
              <div className="grid gap-4 sm:grid-cols-[minmax(0,1fr)_10rem]">
                <Field>
                  <FieldLabel>{t("aio.ds_script")}</FieldLabel>
                  {readScripts ? (
                    <Picker
                      label={t("aio.ds_script")}
                      value={script}
                      onChange={(v) => {
                        setScript(v);
                        setDiff(null);
                      }}
                      options={scripts.map((s) => ({ value: s, label: s }))}
                    />
                  ) : (
                    <Input
                      className="font-mono"
                      value={script ?? ""}
                      onChange={(e) => setScript(e.target.value || null)}
                    />
                  )}
                </Field>
                <Field>
                  <FieldLabel>{t("aio.ds_batch_size")}</FieldLabel>
                  <Input
                    type="number"
                    min={1}
                    max={200}
                    aria-invalid={!batchOk}
                    className="tabular-nums"
                    value={batch}
                    onChange={(e) => setBatch(e.target.value)}
                  />
                  <FieldDescription>{t("aio.ds_batch_hint")}</FieldDescription>
                </Field>
              </div>
              <OptionalFields>
                <OptionalField label={t("aio.ds_target")} set={!!target}>
                  <Field>
                    <FieldLabel>{t("aio.ds_target")}</FieldLabel>
                    <Input
                      className="font-mono"
                      value={target}
                      placeholder={nextSlug(dataset.slug)}
                      onChange={(e) => setTarget(e.target.value)}
                    />
                  </Field>
                </OptionalField>
              </OptionalFields>
              {diff && <DryRun rows={diff} />}
            </>
          )}
        </DialogPanel>
        <DialogFooter>
          <AskAgent scope={scope} text={t("aio.ds_agent_preprocess", { dataset: dataset.slug })} />
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          {source === "script" && (
            <>
              <Button
                variant="outline"
                disabled={!script || !batchOk}
                loading={dry.isPending}
                onClick={() => dry.mutate({ ...input, dry_run: true, sample: 10 })}
              >
                {t("aio.ds_dry_run")}
              </Button>
              <Button
                disabled={!script || !batchOk}
                loading={apply.isPending}
                onClick={() =>
                  apply.mutate({
                    ...input,
                    ...(target.trim() ? { target_slug: target.trim() } : {}),
                  })
                }
              >
                {t("aio.ds_apply")}
              </Button>
            </>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

const KIND_TONE: Record<DiffRow["kind"], string> = {
  same: "text-muted-foreground",
  changed: "text-info-foreground",
  removed: "text-destructive-foreground",
  split: "text-warning-foreground",
  added: "text-success-foreground",
};

/** The dry run: each sampled entry before, and what the hook made of it. */
export function DryRun({ rows }: { rows: DiffRow[] }) {
  const counts = diffCounts(rows);
  const summary = (Object.keys(counts) as DiffRow["kind"][])
    .filter((k) => counts[k] > 0)
    .map((k) => t(`aio.ds_diff_${k}` as MessageKey, { n: counts[k] }))
    .join(" · ");
  return (
    <Step title={t("aio.ds_dry_run_result")}>
      <p className="text-meta text-muted-foreground tabular-nums">{summary}</p>
      <ol className="divide-y rounded-lg border" aria-label={t("aio.ds_dry_run_result")}>
        {rows.map((r, i) => (
          <li
            // biome-ignore lint/suspicious/noArrayIndexKey: dry-run rows have no stable id of their own
            key={i}
            className="grid gap-x-4 gap-y-1 px-3 py-2 sm:grid-cols-[5rem_minmax(0,1fr)_minmax(0,1fr)]"
          >
            <span className={cn("font-medium text-meta", KIND_TONE[r.kind])}>
              {t(`aio.ds_kind_${r.kind}` as MessageKey)}
            </span>
            <EntryCell
              entry={r.before}
              other={r.kind === "changed" ? r.after[0] : undefined}
              strike={r.kind === "removed"}
            />
            <div className="flex min-w-0 flex-col gap-1">
              {r.after.length === 0 ? (
                <span className="text-meta text-muted-foreground">—</span>
              ) : (
                r.after.map((a, j) => (
                  <EntryCell
                    // biome-ignore lint/suspicious/noArrayIndexKey: a split's parts are ordered and unnamed
                    key={j}
                    entry={a}
                    other={r.kind === "changed" ? r.before : undefined}
                  />
                ))
              )}
            </div>
          </li>
        ))}
      </ol>
    </Step>
  );
}

function EntryCell({
  entry,
  other,
  strike,
}: {
  entry?: DatasetEntry;
  other?: DatasetEntry;
  strike?: boolean;
}) {
  if (!entry) return <span className="text-meta text-muted-foreground">—</span>;
  return (
    <div
      className={cn(
        "flex min-w-0 flex-col whitespace-pre-wrap break-words text-meta",
        strike && "line-through opacity-64",
      )}
    >
      <Marked text={entryInput(entry)} other={other && entryInput(other)} />
      <span className="text-muted-foreground">
        → <Marked text={entry.expected ?? ""} other={other && (other.expected ?? "")} />
      </span>
    </div>
  );
}

/** The text, its part that differs from `other` highlighted. */
function Marked({ text, other }: { text: string; other?: string }) {
  if (!text) return <span>—</span>;
  if (other == null || other === text) return <span>{text}</span>;
  const [head, mid, tail] = changedSpan(text, other);
  return (
    <span>
      {head}
      {mid && <mark className="rounded-xs bg-info/16 px-0.5 text-inherit">{mid}</mark>}
      {tail}
    </span>
  );
}

// --- external preprocess ------------------------------------------------------------------------------------------

interface ExportOut {
  url: string;
  format: string;
  files: { url: string; size?: number | null }[] | null;
}

export function ExternalDialog({ scope, onClose }: { scope: Scope; onClose: () => void }) {
  const { project, dataset, envBase } = scope;
  const api = useApi();
  const navigate = useNavigate();
  const [busy, setBusy] = useState<string | null>(null);
  const [links, setLinks] = useState<{ label: string; url: string }[]>([]);
  const [lang, setLang] = useState<ExampleLang>("python");
  const [file, setFile] = useState<File | null>(null);
  const [slug, setSlug] = useState(nextSlug(dataset.slug));
  const [uploading, setUploading] = useState(false);
  const hf = dataset.origin?.kind === "huggingface" && dataset.origin.public;
  const canWrite = can(project, "ai:write");

  const download = async (format: "jsonl" | "csv" | "huggingface") => {
    setBusy(format);
    try {
      const r = await api.op<ExportOut>("ai_eval_datasets.export", {
        project_id: project.id,
        dataset: dataset.id,
        format,
      });
      if (format === "huggingface")
        setLinks(
          (r.files ?? []).map((f, i) => ({
            label: `${i}.parquet${f.size != null ? ` (${formatBytes(f.size)})` : ""}`,
            url: f.url,
          })),
        );
      else {
        setLinks([{ label: `${dataset.slug}.${format}`, url: r.url }]);
        window.location.assign(r.url);
      }
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(null);
    }
  };

  const upload = async () => {
    if (!file) return;
    setUploading(true);
    try {
      const text = await file.text();
      const format = /\.csv$/i.test(file.name) ? "csv" : "jsonl";
      // checked before the dataset exists, so a bad file leaves nothing behind
      const bad = format === "jsonl" ? badJsonlLine(text) : null;
      if (bad) throw new Error(t("aio.ds_bad_line", { n: bad }));
      if (format === "csv" && new Blob([text]).size > MAX_IMPORT_BYTES)
        throw new Error(t("aio.ds_csv_too_big"));
      const d = await api.op<Dataset>("ai_eval_datasets.create", {
        project_id: project.id,
        slug,
        name: `${dataset.name ?? dataset.slug} (${slug})`.slice(0, 200),
      });
      const chunks = format === "csv" ? [text] : jsonlChunks(text);
      let n = 0;
      try {
        for (const data of chunks) {
          const r = await api.op<{ item_ids?: string[] }>("ai_eval_datasets.import", {
            project_id: project.id,
            dataset: d.id,
            format,
            data,
          });
          n += r.item_ids?.length ?? 0;
        }
      } catch (e) {
        // a half-filled copy would hold the slug: drop it (soft delete frees the slug for the retry)
        await api
          .op("ai_eval_datasets.delete", { project_id: project.id, dataset: d.id })
          .catch(() => {});
        throw e;
      }
      toast.success(t("aio.imported", { n }));
      onClose();
      void navigate({ href: `${envBase}/ai/evals/datasets/${d.id}` });
    } catch (e) {
      toast.error(e);
    } finally {
      setUploading(false);
    }
  };

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("aio.ds_external")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-6">
          <Step title={t("aio.ds_step_download")}>
            <div className="flex flex-wrap items-center gap-2">
              {(["jsonl", "csv"] as const).map((f) => (
                <Button
                  key={f}
                  variant="outline"
                  loading={busy === f}
                  onClick={() => void download(f)}
                >
                  <Download aria-hidden />
                  {f.toUpperCase()}
                </Button>
              ))}
              {hf && (
                <Button
                  variant="outline"
                  loading={busy === "huggingface"}
                  onClick={() => void download("huggingface")}
                >
                  <Download aria-hidden />
                  {t("aio.ds_hf_parquet")}
                </Button>
              )}
            </div>
            {links.length > 0 && (
              <ul className="flex flex-col gap-1 text-meta">
                {links.map((l) => (
                  <li key={l.url} className="min-w-0 truncate">
                    <a
                      className="font-mono underline-offset-2 hover:underline"
                      href={l.url}
                      download
                    >
                      {l.label}
                    </a>
                  </li>
                ))}
              </ul>
            )}
            <p className="text-meta text-muted-foreground">{t("aio.ds_link_hint")}</p>
          </Step>
          <Step title={t("aio.ds_step_transform")}>
            <Tabs value={lang} onValueChange={(v) => setLang(v as ExampleLang)}>
              <TabsList>
                {EXAMPLE_LANGS.map((l) => (
                  <TabsTab key={l} value={l}>
                    {t(`aio.ds_lang_${l}` as MessageKey)}
                  </TabsTab>
                ))}
              </TabsList>
              {EXAMPLE_LANGS.map((l) => (
                <TabsPanel key={l} value={l}>
                  <CodeBlock
                    value={example(l, dataset.slug)}
                    label={t(`aio.ds_lang_${l}` as MessageKey)}
                    maxHeight="18rem"
                  />
                </TabsPanel>
              ))}
            </Tabs>
          </Step>
          {canWrite && (
            <Step title={t("aio.ds_step_upload")}>
              <div className="grid gap-3 sm:grid-cols-[minmax(0,1fr)_14rem]">
                <Input
                  type="file"
                  accept=".jsonl,.json,.csv,.txt"
                  aria-label={t("aio.choose_file")}
                  onChange={(e) => setFile(e.target.files?.[0] ?? null)}
                />
                <Input
                  aria-label={t("aio.ds_new_slug")}
                  className="font-mono"
                  value={slug}
                  onChange={(e) => setSlug(e.target.value)}
                />
              </div>
            </Step>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          {canWrite && (
            <Button
              disabled={!file || !slug.trim()}
              loading={uploading}
              onClick={() => void upload()}
            >
              {t("aio.ds_import_as_new")}
            </Button>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
