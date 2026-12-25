// Releases & symbols (14 §5, §6, §8): the repository releases, deploys and commits are imported from, and the one
// debug files come from, with a preview of what its rules would fetch.
import type { Schemas } from "@ket/api";
import { Pencil, Plus, RefreshCw, Search, Trash2 } from "lucide-react";
import { type ReactNode, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { type Column, DataGrid } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { ChoiceField, useScope } from "@/components/scripts/parts";
import { Ago, Section } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { ContextMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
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
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatBytes } from "@/lib/crashes";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { RepoFields, type RepoRef, useForges } from "./pickers";

type Source = NonNullable<Schemas["ReleaseSourcesGetOutput"]["source"]>;
type SourceOut = Schemas["ReleaseSourcesGetOutput"];

export interface Rule {
  source: "release_asset" | "ci_artifact" | "download";
  type: string;
  match?: Partial<Record<"name_glob" | "workflow" | "job" | "branch" | "path", string>>;
  release?: string;
  dist?: string;
  unzip?: boolean;
}

const GIB = 1024 ** 3;
const TYPES = [
  "auto",
  "bundle",
  "sourcemap",
  "dsym",
  "proguard",
  "breakpad",
  "elf",
  "pdb",
  "macho",
  "pe",
  "wasm",
];

type Pair = [string, string];
export const toPairs = (m: unknown): Pair[] =>
  m && typeof m === "object" ? Object.entries(m).map(([k, v]) => [k, String(v)]) : [];
export const fromPairs = (rows: Pair[]) =>
  Object.fromEntries(rows.map(([k, v]) => [k.trim(), v.trim()]).filter(([k]) => k));

/** The rules as the API takes them: empty settings left out. */
export function cleanRules(rules: Rule[]): Rule[] {
  return rules.map((r) => {
    const match = Object.fromEntries(
      Object.entries(r.match ?? {})
        .map(([k, v]) => [k, v?.trim()])
        .filter(([, v]) => v),
    );
    return {
      source: r.source,
      type: r.type,
      match,
      ...(r.release?.trim() ? { release: r.release.trim() } : {}),
      ...(r.dist?.trim() ? { dist: r.dist.trim() } : {}),
      ...(r.unzip ? { unzip: true } : {}),
    };
  });
}

export function ReleaseSources() {
  const { project } = useScope();
  return (
    <div className="col-span-full flex flex-col gap-8">
      {can(project, "releases:read") && <SourceSection type="release" />}
      {can(project, "artifacts:read") && <SourceSection type="artifact" />}
    </div>
  );
}

function SourceSection({ type }: { type: "release" | "artifact" }) {
  const { project } = useScope();
  const op = type === "release" ? "release_sources" : "artifact_sources";
  const input = { project_id: project.id };
  const q = useOpQuery<SourceOut>(`${op}.get`, input, {
    refetchInterval: (r) => (r.state.data?.source?.status === "new" ? 5000 : false),
  });
  const { forges } = useForges(type === "release" ? "release_source" : "artifact_source");
  const [editing, setEditing] = useState(false);
  const sync = useOpMutation(`${op}.sync_now`, {
    onSuccess: () => toast.success(t("rel.sync_queued")),
    onError: (e) => toast.error(e),
  });
  const update = useOpMutation(`${op}.update`, { onError: (e) => toast.error(e) });
  const writes =
    can(project, type === "release" ? "releases:write" : "artifacts:write") &&
    can(project, "integrations:read");
  const s = q.data?.source ?? null;
  const kind = forges.find((i) => i.id === s?.integration_id)?.kind;
  const Form = type === "release" ? ReleaseForm : ArtifactForm;
  return (
    <Section title={t(type === "release" ? "rel.source" : "rel.files")}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.isPending ? (
        <Skeleton className="h-16 w-full" />
      ) : !s ? (
        <div className="flex flex-wrap items-center gap-3">
          <span className="me-auto text-body">
            {t(type === "release" ? "rel.none" : "rel.files_none")}
          </span>
          {writes && (
            <Button variant="outline" onClick={() => setEditing(true)}>
              {t("rel.set_up")}
            </Button>
          )}
        </div>
      ) : (
        <ContextMenu
          className="flex flex-col gap-4"
          actions={
            writes
              ? [
                  {
                    id: "sync",
                    label: t("rel.sync"),
                    icon: <RefreshCw aria-hidden />,
                    disabled: !s.enabled && t("rel.paused"),
                    onSelect: () => sync.mutate(input),
                  },
                  {
                    id: "edit",
                    label: t("rel.edit"),
                    icon: <Pencil aria-hidden />,
                    onSelect: () => setEditing(true),
                  },
                  {
                    id: "enabled",
                    label: t("rel.enabled"),
                    checked: !!s.enabled,
                    onSelect: () => update.mutate({ ...input, enabled: !s.enabled }),
                  },
                ]
              : []
          }
        >
          <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
            <span className="inline-flex min-w-0 items-center gap-2 font-medium font-mono text-mono [&_svg]:size-4">
              {kindIcon(kind ?? "")}
              <span className="truncate">{s.repository}</span>
            </span>
            <span className="inline-flex items-center gap-2 text-meta text-muted-foreground">
              <StatusBadge
                status={s.enabled ? s.status : "paused"}
                label={t(
                  !s.enabled
                    ? "rel.paused"
                    : s.status === "error"
                      ? "forge.state_error"
                      : s.status === "new"
                        ? "forge.state_new"
                        : "forge.state_ok",
                )}
              />
              {s.last_sync_at && <Ago at={s.last_sync_at} />}
            </span>
            {writes && (
              <span className="ms-auto flex items-center gap-2">
                <Switch
                  checked={!!s.enabled}
                  aria-label={t("rel.enabled")}
                  disabled={update.isPending}
                  onCheckedChange={(enabled) => update.mutate({ ...input, enabled })}
                />
                <Button
                  size="sm"
                  variant="outline"
                  disabled={!s.enabled}
                  loading={sync.isPending}
                  onClick={() => sync.mutate(input)}
                >
                  <RefreshCw aria-hidden />
                  {t("rel.sync")}
                </Button>
                <Button size="sm" variant="outline" onClick={() => setEditing(true)}>
                  <Pencil aria-hidden />
                  {t("rel.edit")}
                </Button>
              </span>
            )}
          </div>
          {s.last_error && (
            <Alert variant="error">
              <AlertDescription className="text-foreground">{s.last_error}</AlertDescription>
            </Alert>
          )}
          <Stats stats={s.stats} />
        </ContextMenu>
      )}
      {editing && <Form source={s} onClose={() => setEditing(false)} />}
    </Section>
  );
}

function Stats({ stats }: { stats: Source["stats"] }) {
  const shown = (["imported", "updated", "queued", "skipped"] as const).filter(
    (k) => typeof stats?.[k] === "number",
  );
  const warnings = Array.isArray(stats?.warnings) ? stats.warnings.map(String) : [];
  if (shown.length + warnings.length === 0) return null;
  return (
    <div className="flex flex-col gap-1.5 text-meta text-muted-foreground">
      {shown.length > 0 && (
        <span className="flex flex-wrap gap-x-4 tabular-nums">
          {shown.map((k) => (
            <span key={k}>
              {t(`rel.stat_${k}`)}{" "}
              <span className="text-foreground">{formatNumber(Number(stats?.[k]))}</span>
            </span>
          ))}
        </span>
      )}
      {warnings.map((w) => (
        <span key={w} className="break-words text-warning-foreground">
          {w}
        </span>
      ))}
    </div>
  );
}

/** The dialog around both forms: the repository, the settings, one save. */
function SourceDialog({
  type,
  repo,
  setRepo,
  config,
  footer,
  onClose,
  children,
}: {
  type: "release" | "artifact";
  repo: RepoRef;
  setRepo: (r: RepoRef) => void;
  config: () => Record<string, unknown>;
  footer?: ReactNode;
  onClose: () => void;
  children: ReactNode;
}) {
  const { project } = useScope();
  const save = useOpMutation(
    type === "release" ? "release_sources.update" : "artifact_sources.update",
    {
      onSuccess: () => {
        toast.success(t("settings.saved"));
        onClose();
      },
    },
  );
  return (
    <Dialog open onOpenChange={(o) => !o && !save.isPending && onClose()}>
      <DialogPopup className="max-w-2xl">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            // a dialog in the tree of a form: its submit is its own
            e.stopPropagation();
            save.mutate({
              project_id: project.id,
              integration: repo.integration,
              repository: repo.repository,
              config: config(),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t(type === "release" ? "rel.source" : "rel.files")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-5">
            <RepoFields
              capability={type === "release" ? "release_source" : "artifact_source"}
              value={repo}
              onChange={setRepo}
            />
            {children}
            <ErrorFix error={save.error} className="text-body" />
          </DialogPanel>
          <DialogFooter>
            {footer && <span className="me-auto">{footer}</span>}
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button
              type="submit"
              loading={save.isPending}
              disabled={!repo.integration || !repo.repository}
            >
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

const useRepoState = (s: Source | null) =>
  useState<RepoRef>({
    integration: s?.integration_id ?? null,
    repository: s?.repository ?? null,
  });

/** Rows of two texts (a map): the left one names, an empty left one is left out. */
function Pairs({
  label,
  left,
  right,
  add,
  rows,
  onChange,
  options,
  placeholder,
}: {
  label: string;
  left: string;
  right: string;
  add: string;
  rows: Pair[];
  onChange: (rows: Pair[]) => void;
  /** the right side is one of these */
  options?: { value: string; label: string }[];
  placeholder: Pair;
}) {
  const set = (i: number, at: 0 | 1, v: string) =>
    onChange(rows.map((r, k) => (k === i ? (at ? [r[0], v] : [v, r[1]]) : r)));
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-2 font-medium text-muted-foreground text-sm/4">{label}</legend>
      {rows.map((r, i) => (
        <div
          // biome-ignore lint/suspicious/noArrayIndexKey: positional rows, a key made of the text would lose the focus
          key={i}
          className="grid grid-cols-[minmax(0,1fr)_minmax(0,1fr)_auto] gap-2 transition-[opacity,translate] spring-gentle starting:-translate-y-1 starting:opacity-0"
        >
          <Input
            aria-label={t("rel.row_n", { label: left, n: i + 1 })}
            className="font-mono"
            value={r[0]}
            placeholder={placeholder[0]}
            onChange={(e) => set(i, 0, e.target.value)}
          />
          {options ? (
            <Select items={options} value={r[1]} onValueChange={(v) => set(i, 1, String(v ?? ""))}>
              <SelectTrigger aria-label={t("rel.row_n", { label: right, n: i + 1 })}>
                <SelectValue placeholder={right} />
              </SelectTrigger>
              <SelectPopup>
                {options.map((o) => (
                  <SelectItem key={o.value} value={o.value}>
                    {o.label}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
          ) : (
            <Input
              aria-label={t("rel.row_n", { label: right, n: i + 1 })}
              className="font-mono"
              value={r[1]}
              placeholder={placeholder[1]}
              onChange={(e) => set(i, 1, e.target.value)}
            />
          )}
          <Button
            type="button"
            size="icon"
            variant="ghost"
            aria-label={t("rel.row_remove", { n: i + 1 })}
            onClick={() => onChange(rows.filter((_, k) => k !== i))}
          >
            <Trash2 aria-hidden />
          </Button>
        </div>
      ))}
      <Button
        type="button"
        size="sm"
        variant="outline"
        className="self-start"
        onClick={() => onChange([...rows, ["", ""]])}
      >
        <Plus aria-hidden />
        {add}
      </Button>
    </fieldset>
  );
}

function Toggle({
  label,
  help,
  checked,
  onChange,
}: {
  label: string;
  help?: string;
  checked: boolean;
  onChange: (on: boolean) => void;
}) {
  return (
    <Field className="flex-row items-start gap-3">
      <Switch aria-label={label} checked={checked} onCheckedChange={onChange} />
      <span className="flex flex-col gap-1">
        <FieldLabel>{label}</FieldLabel>
        {help && <FieldDescription>{help}</FieldDescription>}
      </span>
    </Field>
  );
}

// --- releases -----------------------------------------------------------------------------------------------------

function ReleaseForm({ source, onClose }: { source: Source | null; onClose: () => void }) {
  const { project } = useScope();
  const c = source?.config ?? {};
  const text = (k: string, usual = "") => (typeof c[k] === "string" ? (c[k] as string) : usual);
  const [repo, setRepo] = useRepoState(source);
  const [from, setFrom] = useState(text("from", "releases"));
  const [filter, setFilter] = useState(text("tag_filter"));
  const [prereleases, setPrereleases] = useState(c.include_prereleases !== false);
  const [drafts, setDrafts] = useState(c.drafts === true);
  const [version, setVersion] = useState(text("version_template", "{tag}"));
  const [templates, setTemplates] = useState<Pair[]>(
    Array.isArray(c.templates)
      ? c.templates.map((x: { match?: string; template?: string }) => [
          x.match ?? "",
          x.template ?? "",
        ])
      : [],
  );
  const [envs, setEnvs] = useState(toPairs(c.environment_map));
  const [paths, setPaths] = useState(toPairs(c.path_map));
  const { forges } = useForges("release_source");
  // Bitbucket has no releases
  const tagsOnly = !!forges.find((i) => i.id === repo.integration)?.kind?.startsWith("bitbucket");
  const config = () => ({
    from: tagsOnly ? "tags" : from,
    tag_filter: filter.trim() || null,
    include_prereleases: prereleases,
    drafts,
    version_template: version.trim() || null,
    templates: templates
      .filter(([match, template]) => match.trim() && template.trim())
      .map(([match, template]) => ({ match: match.trim(), template: template.trim() })),
    environment_map: Object.fromEntries(Object.entries(fromPairs(envs)).filter(([, slug]) => slug)),
    path_map: fromPairs(paths),
  });
  return (
    <SourceDialog type="release" repo={repo} setRepo={setRepo} config={config} onClose={onClose}>
      <div className="grid gap-4 sm:grid-cols-2">
        <ChoiceField
          label={t("rel.from")}
          value={tagsOnly ? "tags" : from}
          onChange={setFrom}
          choices={(tagsOnly ? ["tags"] : ["releases", "tags"]).map((v) => ({
            value: v,
            label: t(`rel.from_${v}` as MessageKey),
          }))}
        />
        <Field>
          <FieldLabel>{t("rel.version")}</FieldLabel>
          <Input
            className="font-mono"
            value={version}
            placeholder="{tag}"
            onChange={(e) => setVersion(e.target.value)}
          />
          <FieldDescription>{t("rel.version_help")}</FieldDescription>
        </Field>
      </div>
      <Toggle label={t("rel.prereleases")} checked={prereleases} onChange={setPrereleases} />
      <OptionalFields>
        <OptionalField label={t("rel.tag_filter")} set={filter !== ""}>
          <Field>
            <FieldLabel>{t("rel.tag_filter")}</FieldLabel>
            <Input
              className="font-mono"
              value={filter}
              placeholder="web-v*"
              onChange={(e) => setFilter(e.target.value)}
            />
          </Field>
        </OptionalField>
        <OptionalField
          label={t("rel.templates")}
          set={templates.length > 0}
          onOpen={() => setTemplates([["", ""]])}
        >
          <Pairs
            label={t("rel.templates")}
            left={t("rel.template_match")}
            right={t("rel.template_version")}
            add={t("rel.template_add")}
            placeholder={["web-v*", "web@{version}"]}
            rows={templates}
            onChange={setTemplates}
          />
        </OptionalField>
        <OptionalField
          label={t("rel.env_map")}
          set={envs.length > 0}
          onOpen={() => setEnvs([["", ""]])}
        >
          <Pairs
            label={t("rel.env_map")}
            left={t("rel.env_forge")}
            right={t("rel.env_ket")}
            add={t("rel.env_add")}
            placeholder={["prod", ""]}
            options={project.environments.map((e) => ({ value: e.slug, label: e.name }))}
            rows={envs}
            onChange={setEnvs}
          />
        </OptionalField>
        <OptionalField
          label={t("rel.path_map")}
          set={paths.length > 0}
          onOpen={() => setPaths([["", ""]])}
        >
          <Pairs
            label={t("rel.path_map")}
            left={t("rel.path_from")}
            right={t("rel.path_to")}
            add={t("rel.path_add")}
            placeholder={["webpack://./src/", "src/"]}
            rows={paths}
            onChange={setPaths}
          />
          <p className="text-meta text-muted-foreground">{t("rel.path_map_help")}</p>
        </OptionalField>
        <OptionalField label={t("rel.drafts")} set={drafts} onOpen={() => setDrafts(true)}>
          <Toggle label={t("rel.drafts")} checked={drafts} onChange={setDrafts} />
        </OptionalField>
      </OptionalFields>
    </SourceDialog>
  );
}

// --- debug files --------------------------------------------------------------------------------------------------

/** What a kind of forge can hand over (14 §6). */
const RULE_SOURCES: Record<string, Rule["source"][]> = {
  bitbucket: ["download"],
  bitbucket_dc: ["download"],
};

const gib = (v: unknown) => (typeof v === "number" ? String(Number((v / GIB).toFixed(2))) : "");

function ArtifactForm({ source, onClose }: { source: Source | null; onClose: () => void }) {
  const { project } = useScope();
  const c = source?.config ?? {};
  const [repo, setRepo] = useRepoState(source);
  const { forges } = useForges("artifact_source");
  const kind = forges.find((i) => i.id === repo.integration)?.kind ?? "";
  const sources = RULE_SOURCES[kind] ?? (["release_asset", "ci_artifact"] as const);
  const [rules, setRules] = useState<Rule[]>(
    Array.isArray(c.rules) && c.rules.length > 0
      ? (c.rules as Rule[])
      : [{ source: "release_asset", type: "auto", match: { name_glob: "" } }],
  );
  const [perRun, setPerRun] = useState(gib(c.per_run_bytes));
  const [perDay, setPerDay] = useState(gib(c.per_day_bytes));
  const [external, setExternal] = useState(c.allow_external === true);
  const preview = useOpMutation<Schemas["ForgesPreviewRulesOutput"]>("forges.preview_rules");
  const change = (set: () => void) => {
    set();
    preview.reset();
  };
  const bytes = (v: string) => (Number(v) > 0 ? Math.round(Number(v) * GIB) : null);
  // a forge without releases or CI files has one source
  const known = rules.map((r) =>
    (sources as readonly string[]).includes(r.source) ? r : { ...r, source: sources[0] },
  );
  const config = () => ({
    rules: cleanRules(known),
    per_run_bytes: bytes(perRun),
    per_day_bytes: bytes(perDay),
    allow_external: external || null,
  });
  const set = (i: number, r: Partial<Rule>) =>
    change(() => setRules(known.map((x, k) => (k === i ? { ...x, ...r } : x))));
  return (
    <SourceDialog
      type="artifact"
      repo={repo}
      setRepo={(r) => change(() => setRepo(r))}
      config={config}
      onClose={onClose}
      footer={
        <Button
          type="button"
          variant="ghost"
          loading={preview.isPending}
          disabled={!repo.integration || !repo.repository}
          onClick={() =>
            preview.mutate({
              project_id: project.id,
              integration: repo.integration,
              repository: repo.repository,
              config: config(),
            })
          }
        >
          <Search aria-hidden />
          {t("rel.preview")}
        </Button>
      }
    >
      <fieldset className="flex flex-col gap-3">
        <legend className="mb-3 font-medium text-muted-foreground text-sm/4">
          {t("rel.rules")}
        </legend>
        {known.map((r, i) => (
          <RuleRow
            // biome-ignore lint/suspicious/noArrayIndexKey: positional, the first match wins
            key={i}
            n={i + 1}
            rule={r}
            sources={sources}
            onChange={(x) => set(i, x)}
            onRemove={
              known.length > 1
                ? () => change(() => setRules(known.filter((_, k) => k !== i)))
                : undefined
            }
          />
        ))}
        {known.length < 20 && (
          <Button
            type="button"
            size="sm"
            variant="outline"
            className="self-start"
            onClick={() =>
              change(() =>
                setRules([
                  ...known,
                  { source: sources[0], type: "auto", match: { name_glob: "" } },
                ]),
              )
            }
          >
            <Plus aria-hidden />
            {t("rel.rule_add")}
          </Button>
        )}
      </fieldset>
      <OptionalFields>
        <OptionalField label={t("rel.per_run")} set={perRun !== ""}>
          <Limit label={t("rel.per_run")} value={perRun} onChange={setPerRun} usual="5" />
        </OptionalField>
        <OptionalField label={t("rel.per_day")} set={perDay !== ""}>
          <Limit label={t("rel.per_day")} value={perDay} onChange={setPerDay} usual="20" />
        </OptionalField>
        {kind === "gitlab" && (
          <OptionalField
            label={t("rel.external")}
            set={external}
            onOpen={() => change(() => setExternal(true))}
          >
            <Toggle
              label={t("rel.external")}
              help={t("rel.external_help")}
              checked={external}
              onChange={(v) => change(() => setExternal(v))}
            />
          </OptionalField>
        )}
      </OptionalFields>
      <ErrorFix error={preview.error} className="text-body" />
      {preview.data && (
        <div ref={showResult}>
          <Preview files={preview.data.files ?? []} />
        </div>
      )}
    </SourceDialog>
  );
}

function Limit({
  label,
  value,
  onChange,
  usual,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  usual: string;
}) {
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        type="number"
        min={0.01}
        step="any"
        className="max-w-48"
        placeholder={usual}
        value={value}
        onChange={(e) => onChange(e.target.value)}
      />
    </Field>
  );
}

function RuleRow({
  n,
  rule,
  sources,
  onChange,
  onRemove,
}: {
  n: number;
  rule: Rule;
  sources: readonly Rule["source"][];
  onChange: (r: Partial<Rule>) => void;
  onRemove?: () => void;
}) {
  const m = rule.match ?? {};
  const ci = rule.source === "ci_artifact";
  const field = (key: keyof NonNullable<Rule["match"]>, label: string, placeholder: string) => (
    <OptionalField key={key} label={label} set={!!m[key]}>
      <Field>
        <FieldLabel>{label}</FieldLabel>
        <Input
          className="font-mono"
          placeholder={placeholder}
          value={m[key] ?? ""}
          onChange={(e) => onChange({ match: { ...m, [key]: e.target.value } })}
        />
      </Field>
    </OptionalField>
  );
  return (
    <section
      aria-label={t("rel.rule", { n })}
      className="flex flex-col gap-3 rounded-lg border bg-muted/30 p-3 transition-[opacity,translate] spring-gentle starting:-translate-y-1 starting:opacity-0"
    >
      <div className="grid items-end gap-3 sm:grid-cols-[minmax(0,1fr)_minmax(0,1fr)_minmax(0,1fr)_auto]">
        <ChoiceField
          label={t("rel.rule_source")}
          value={rule.source}
          onChange={(v) => onChange({ source: v as Rule["source"] })}
          choices={sources.map((v) => ({ value: v, label: t(`rel.rule_${v}` as MessageKey) }))}
        />
        <Field>
          <FieldLabel>{t("rel.rule_name")}</FieldLabel>
          <Input
            className="font-mono"
            placeholder="*.dSYM.zip"
            value={m.name_glob ?? ""}
            onChange={(e) => onChange({ match: { ...m, name_glob: e.target.value } })}
          />
        </Field>
        <ChoiceField
          label={t("rel.rule_type")}
          value={rule.type}
          onChange={(type) => onChange({ type })}
          choices={TYPES.map((v) => ({ value: v, label: v === "auto" ? t("rel.type_auto") : v }))}
        />
        {onRemove && (
          <Button
            type="button"
            size="icon"
            variant="ghost"
            aria-label={t("rel.row_remove", { n })}
            onClick={onRemove}
          >
            <Trash2 aria-hidden />
          </Button>
        )}
      </div>
      <OptionalFields>
        <OptionalField
          label={t("rel.rule_unzip")}
          set={!!rule.unzip}
          onOpen={() => onChange({ unzip: true })}
        >
          <Toggle
            label={t("rel.rule_unzip")}
            checked={!!rule.unzip}
            onChange={(unzip) => onChange({ unzip })}
          />
        </OptionalField>
        {ci && field("workflow", t("rel.rule_workflow"), "build.yml")}
        {ci && field("job", t("rel.rule_job"), "build:android")}
        {ci && field("branch", t("rel.rule_branch"), "main")}
        {ci && field("path", t("rel.rule_path"), "app/build/outputs/mapping/release/mapping.txt")}
        {(["release", "dist"] as const).map((k) => (
          <OptionalField key={k} label={t(`rel.rule_${k}`)} set={!!rule[k]}>
            <Field>
              <FieldLabel>{t(`rel.rule_${k}`)}</FieldLabel>
              <Input
                className="font-mono"
                placeholder={k === "release" ? "{release}" : "ios"}
                value={rule[k] ?? ""}
                onChange={(e) => onChange({ [k]: e.target.value })}
              />
            </Field>
          </OptionalField>
        ))}
      </OptionalFields>
    </section>
  );
}

/** The answer comes below a long form: bring it into view. */
const showResult = (el: HTMLElement | null) => el?.scrollIntoView?.({ block: "nearest" });

type PreviewFile = NonNullable<Schemas["ForgesPreviewRulesOutput"]["files"]>[number];

function Preview({ files }: { files: PreviewFile[] }) {
  const columns: Column<PreviewFile>[] = [
    {
      id: "file",
      header: t("rel.preview_file"),
      title: (f) => f.name,
      className: "max-w-64",
      cell: (f) => <span className="truncate font-mono text-mono">{f.name}</span>,
    },
    {
      id: "release",
      header: t("rel.rule_release"),
      cell: (f) => <span className="font-mono text-mono">{f.release ?? "—"}</span>,
    },
    {
      id: "size",
      header: t("rel.preview_size"),
      numeric: true,
      cell: (f) => (f.size == null ? "—" : formatBytes(f.size)),
    },
    {
      id: "status",
      header: t("rel.preview_status"),
      cell: (f) => (
        <StatusBadge
          tone={f.status === "fetch" ? "success" : "warning"}
          label={t(`rel.preview_${f.status}` as MessageKey)}
        />
      ),
    },
  ];
  return files.length === 0 ? (
    <p role="status" className="text-body text-muted-foreground">
      {t("rel.preview_none")}
    </p>
  ) : (
    <DataGrid
      id="artifact-preview"
      label={t("rel.preview_files")}
      columns={columns}
      rows={files}
      rowKey={(f) => `${f.rule}-${f.key}`}
      controls={false}
    />
  );
}
