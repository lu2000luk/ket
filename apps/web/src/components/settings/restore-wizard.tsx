// The restore wizard (13 §11, §8): source (catalog, a destination URL, or an upload in resumable chunks) → key
// (the passphrase when the file needs one) → dry run report (per-table backup vs target counts, schema steps,
// warnings) → mode and scope → confirm by typing the scope's slug → progress with the maintenance notice and the
// final report. Also the report view of the Restores drawer.

import type { Schemas } from "@ket/api";
import { Check, CircleDashed, FileUp, LoaderCircle, Wrench } from "lucide-react";
import { type ReactNode, useEffect, useId, useMemo, useRef, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FactsList } from "@/components/page";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Progress, ProgressIndicator, ProgressTrack } from "@/components/ui/progress";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { type OpInput, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { uploadChunks } from "@/lib/backups";
import { formatBytes } from "@/lib/crashes";
import { useOpAll } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import {
  type Backup,
  type BackupPlace,
  BackupStatus,
  needsPassphrase,
  type Restore,
  scopeName,
  scopeSlug,
} from "./backups";
import { when } from "./kit";

type Step = "source" | "key" | "dry" | "mode" | "confirm" | "run";
const STEPS: Step[] = ["source", "key", "dry", "mode", "confirm", "run"];
type SourceKind = "catalog" | "url" | "upload";
const DONE = new Set(["ok", "failed", "cancelled"]);

export interface Target {
  kind: "instance" | "org" | "project" | "env";
  org_id?: string;
  project_id?: string;
  env_id?: string;
}

/** Does a backup of scope `b` hold target `x`? (an instance backup holds everything). */
function holds(b: Target, x: Target): boolean {
  if (b.kind === "instance") return true;
  if (b.kind === "org") return x.kind !== "instance" && x.org_id === b.org_id;
  if (b.kind === "project")
    return (x.kind === "project" || x.kind === "env") && x.project_id === b.project_id;
  return x.kind === "env" && x.env_id === b.env_id;
}

const backupTarget = (b: Backup): Target => ({
  kind: b.scope,
  org_id: b.org_id ?? undefined,
  project_id: b.project_id ?? undefined,
  env_id: b.env_id ?? undefined,
});

/** The targets this place may restore into (narrowest place first is never needed: the place's own scope and below). */
export function targetsOf(place: BackupPlace): Target[] {
  const out: Target[] = [];
  if (place.kind === "instance") out.push({ kind: "instance" });
  const orgs = place.kind === "instance" ? place.orgs : [place.org];
  for (const o of orgs) {
    if (place.kind !== "project") out.push({ kind: "org", org_id: o.id });
    for (const p of o.projects) {
      if (place.kind === "project" && p.id !== place.project?.id) continue;
      out.push({ kind: "project", org_id: o.id, project_id: p.id });
      for (const e of p.environments)
        out.push({ kind: "env", org_id: o.id, project_id: p.id, env_id: e.id });
    }
  }
  return out;
}

/** The header's auth state in words (the API sends verified / unverified / unauthenticated). */
export const authLabel = (auth: string) => t(`bk.auth_${auth}` as MessageKey) ?? auth;

const keyOf = (x: Target) => [x.kind, x.org_id, x.project_id, x.env_id].filter(Boolean).join(":");

export function RestoreWizard({
  place,
  backup,
  upload,
  onClose,
}: {
  place: BackupPlace;
  backup?: Backup;
  upload?: boolean;
  onClose: () => void;
}) {
  const org = place.org.id;
  const api = useApi();
  const [step, setStep] = useState<Step>("source");
  const [kind, setKind] = useState<SourceKind>(upload ? "upload" : "catalog");
  const [backupId, setBackupId] = useState<string>(backup?.id ?? "");
  const [url, setUrl] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [acceptUnauth, setAcceptUnauth] = useState(false);
  const [dryId, setDryId] = useState<string | null>(null);
  const [runId, setRunId] = useState<string | null>(null);
  const [mode, setMode] = useState<"replace" | "empty">("replace");
  const [target, setTarget] = useState<string>("");
  const [keepMaintenance, setKeepMaintenance] = useState(false);
  const [skipPre, setSkipPre] = useState(false);
  const [skipPreverify, setSkipPreverify] = useState(false);
  const [typed, setTyped] = useState("");
  // a dry run (and the typed slug) stands only for the source and key it ran with
  // biome-ignore lint/correctness/useExhaustiveDependencies: reset on these inputs
  useEffect(() => {
    setDryId(null);
    setTyped("");
  }, [kind, backupId, url, passphrase, acceptUnauth]);

  const catalog = useOpAll<Schemas["BackupsListOutput"]>("backups.list", {
    org_id: org,
    limit: 200,
  });
  const allTargets = useMemo(() => targetsOf(place), [place]);
  const usable = (catalog.data?.backups ?? []).filter(
    (b) =>
      (b.status === "ok" || b.status === "ok_with_warnings") &&
      allTargets.some((x) => holds(backupTarget(b), x)),
  );
  const chosen = useOpQuery<Backup>(
    "backups.get",
    { org_id: org, backup_id: backupId },
    { enabled: kind !== "url" && !!backupId },
  );
  const header = (chosen.data?.header ?? backup?.header ?? null) as { auth?: string } | null;
  const pass = kind === "url" ? "optional" : needsPassphrase(header);
  const unauth = header?.auth === "none";
  // a URL's header is unknown until the dry run reads it, so its "auth none" opt-in is always offered
  const offerUnauth = unauth || kind === "url";
  const scopeOfBackup = chosen.data
    ? backupTarget(chosen.data)
    : backup
      ? backupTarget(backup)
      : null;
  const targets = scopeOfBackup ? allTargets.filter((x) => holds(scopeOfBackup, x)) : allTargets;
  const chosenTarget = targets.find((x) => keyOf(x) === target) ?? targets[0];

  const source: OpInput = kind === "url" ? { url: url.trim() } : { backup_id: backupId };
  const key: OpInput = {
    ...(passphrase ? { passphrase } : {}),
    ...(acceptUnauth ? { accept_unauthenticated: true } : {}),
  };
  const create = useOpMutation<Restore>("restores.create", { onError: (e) => toast.error(e) });
  const dry = useRestore(org, dryId);
  const run = useRestore(org, runId);
  const instanceAdmin = can(place.org, "instance:admin");
  const uploader = can(place.org, "backups:write") && can(place.org, "data:export");
  const slug = chosenTarget ? scopeSlug(place, chosenTarget) : "";

  function scopeInput(x: Target | undefined): OpInput {
    if (!x) return {};
    return {
      scope: x.kind,
      ...(x.project_id ? { project_id: x.project_id } : {}),
      ...(x.env_id ? { env_id: x.env_id } : {}),
    };
  }

  function startDry() {
    // the dry run reads into the place's own scope (the whole backup on the admin page)
    const x = place.kind === "instance" ? undefined : targets[0];
    create.mutate(
      { org_id: org, ...source, ...key, mode: "dry_run", ...scopeInput(x) },
      { onSuccess: (r) => setDryId(r.id) },
    );
  }

  function startRun() {
    create.mutate(
      {
        org_id: org,
        ...source,
        ...key,
        mode,
        ...scopeInput(chosenTarget),
        ...(keepMaintenance ? { keep_maintenance: true } : {}),
        ...(skipPreverify ? { skip_preverify: true } : {}),
        ...(skipPre && mode === "replace"
          ? {
              skip_pre_restore: true,
              confirm_scope:
                chosenTarget?.kind === "instance"
                  ? "instance"
                  : (chosenTarget?.env_id ?? chosenTarget?.project_id ?? chosenTarget?.org_id),
            }
          : {}),
      },
      {
        onSuccess: (r) => {
          setRunId(r.id);
          setStep("run");
        },
      },
    );
  }

  const ready: Record<Step, boolean> = {
    source: kind === "url" ? /^(s3|r2|hf|file):\/\//.test(url.trim()) : !!backupId,
    key: (pass !== "required" || passphrase.length > 0) && (!unauth || acceptUnauth),
    dry: dry.data?.status === "ok",
    mode: !!chosenTarget,
    confirm: typed === slug && slug !== "",
    run: true,
  };
  const at = STEPS.indexOf(step);
  const next = () => setStep(STEPS[Math.min(at + 1, STEPS.length - 1)]);
  const back = () => setStep(STEPS[Math.max(at - 1, 0)]);

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("bk.restore_title")}</DialogTitle>
          <StepList at={at} />
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-5">
          {step === "source" && (
            <>
              <Tabs value={kind} onValueChange={(v) => setKind(v as SourceKind)}>
                <TabsList variant="segmented">
                  <TabsTab value="catalog">{t("bk.src_catalog")}</TabsTab>
                  <TabsTab value="url">{t("bk.src_url")}</TabsTab>
                  {uploader && <TabsTab value="upload">{t("bk.src_upload")}</TabsTab>}
                </TabsList>
              </Tabs>
              {kind === "catalog" && (
                <Field>
                  <FieldLabel>{t("bk.f_backup")}</FieldLabel>
                  <Select
                    items={usable.map((b) => ({ value: b.id, label: backupLabel(place, b) }))}
                    value={backupId}
                    onValueChange={(v) => setBackupId(String(v ?? ""))}
                  >
                    <SelectTrigger aria-label={t("bk.f_backup")}>
                      <SelectValue placeholder={t("bk.pick_backup")} />
                    </SelectTrigger>
                    <SelectPopup>
                      {usable.map((b) => (
                        <SelectItem key={b.id} value={b.id}>
                          {backupLabel(place, b)}
                        </SelectItem>
                      ))}
                    </SelectPopup>
                  </Select>
                  {catalog.data && usable.length === 0 && (
                    <FieldDescription>{t("bk.no_usable")}</FieldDescription>
                  )}
                </Field>
              )}
              {kind === "url" && (
                <Field>
                  <FieldLabel>{t("bk.f_url")}</FieldLabel>
                  <Input
                    value={url}
                    className="font-mono"
                    placeholder="s3://acme-backups/ket/instance/2026/12/bkp_….ketbak"
                    onChange={(e) => setUrl(e.target.value)}
                  />
                  <FieldDescription>{t("bk.url_hint")}</FieldDescription>
                </Field>
              )}
              {kind === "upload" && (
                <UploadBox orgId={org} api={api} done={backupId} onDone={setBackupId} />
              )}
            </>
          )}

          {step === "key" && (
            <>
              {pass === "no" && !unauth && (
                <p className="text-body text-muted-foreground">{t("bk.key_none")}</p>
              )}
              {pass !== "no" && (
                <Field>
                  <FieldLabel>
                    {t("bk.passphrase")}
                    {pass === "optional" && <span className="font-normal">{t("bk.optional")}</span>}
                  </FieldLabel>
                  <Input
                    type="password"
                    autoComplete="off"
                    value={passphrase}
                    onChange={(e) => setPassphrase(e.target.value)}
                  />
                  {pass === "optional" && (
                    <FieldDescription>{t("bk.key_keyring_hint")}</FieldDescription>
                  )}
                </Field>
              )}
              {offerUnauth && (
                <Field>
                  <FieldLabel>
                    <Checkbox
                      checked={acceptUnauth}
                      onCheckedChange={(v) => setAcceptUnauth(v === true)}
                    />
                    {t("bk.accept_unauth")}
                  </FieldLabel>
                  {kind === "url" && (
                    <FieldDescription>{t("bk.accept_unauth_hint")}</FieldDescription>
                  )}
                </Field>
              )}
            </>
          )}

          {step === "dry" && (
            <>
              {!dryId && (
                <div className="flex flex-col items-start gap-3">
                  <p className="text-body text-muted-foreground">{t("bk.dry_intro")}</p>
                  <Button loading={create.isPending} onClick={startDry}>
                    {t("bk.start_dry")}
                  </Button>
                </div>
              )}
              {dry.data && !DONE.has(dry.data.status) && <Working status={dry.data.status} />}
              {dry.data?.status === "failed" && (
                <Alert variant="error">
                  <AlertTitle>{t("bk.dry_failed")}</AlertTitle>
                  <AlertDescription className="[overflow-wrap:anywhere]">
                    {dry.data.error}
                  </AlertDescription>
                </Alert>
              )}
              {dry.data?.report && <ReportView report={dry.data.report} />}
            </>
          )}

          {step === "mode" && (
            <>
              <RadioGroup
                aria-label={t("bk.f_mode")}
                className="grid gap-2 sm:grid-cols-2"
                value={mode}
                onValueChange={(v) => setMode(v as "replace" | "empty")}
              >
                <ModeCard
                  value="replace"
                  title={t("bk.mode_replace")}
                  body={t("bk.mode_replace_body")}
                />
                <ModeCard
                  value="empty"
                  disabled={!instanceAdmin}
                  title={t("bk.mode_empty")}
                  body={t("bk.mode_empty_body")}
                />
              </RadioGroup>
              <Field>
                <FieldLabel>{t("bk.col_target")}</FieldLabel>
                <Select
                  items={targets.map((x) => ({ value: keyOf(x), label: scopeName(place, x) }))}
                  value={chosenTarget ? keyOf(chosenTarget) : ""}
                  onValueChange={(v) => setTarget(String(v ?? ""))}
                >
                  <SelectTrigger aria-label={t("bk.col_target")}>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {targets.map((x) => (
                      <SelectItem key={keyOf(x)} value={keyOf(x)}>
                        {scopeName(place, x)}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </Field>
              <div className="flex flex-col gap-3">
                <SwitchRow
                  label={t("bk.keep_maintenance")}
                  checked={keepMaintenance}
                  onChange={setKeepMaintenance}
                />
                {mode === "replace" && (
                  <SwitchRow
                    label={t("bk.skip_pre")}
                    hint={t("bk.skip_pre_hint")}
                    checked={skipPre}
                    onChange={setSkipPre}
                  />
                )}
                {kind === "url" && (
                  <SwitchRow
                    label={t("bk.skip_preverify")}
                    hint={t("bk.skip_preverify_hint")}
                    checked={skipPreverify}
                    onChange={setSkipPreverify}
                  />
                )}
              </div>
            </>
          )}

          {step === "confirm" && chosenTarget && (
            <>
              <FactsList
                facts={[
                  { label: t("bk.f_source"), value: kind === "url" ? url : backupId, mono: true },
                  { label: t("bk.f_mode"), value: t(`bk.mode_${mode}` as MessageKey) },
                  { label: t("bk.col_target"), value: scopeName(place, chosenTarget) },
                  {
                    label: t("bk.f_pre_restore"),
                    value: mode === "replace" && !skipPre ? t("bk.pre_restore_yes") : t("bk.none"),
                  },
                ]}
              />
              <Alert variant="warning">
                <Wrench aria-hidden />
                <AlertTitle>{t("bk.confirm_title")}</AlertTitle>
                <AlertDescription>
                  {t(mode === "replace" ? "bk.confirm_replace" : "bk.confirm_empty")}
                </AlertDescription>
              </Alert>
              <Field>
                <FieldLabel>{t("settings.type_to_confirm", { text: slug })}</FieldLabel>
                <Input
                  value={typed}
                  autoComplete="off"
                  className="font-mono"
                  onChange={(e) => setTyped(e.target.value)}
                />
              </Field>
            </>
          )}

          {step === "run" && <RunProgress restore={run.data} plan={dry.data?.report ?? null} />}
        </DialogPanel>
        <DialogFooter>
          {step === "run" ? (
            <Button variant="outline" onClick={onClose}>
              {run.data && DONE.has(run.data.status) ? t("bk.close") : t("bk.hide")}
            </Button>
          ) : (
            <>
              {at > 0 && (
                <Button variant="outline" onClick={back} className="sm:me-auto">
                  {t("bk.back")}
                </Button>
              )}
              {step === "confirm" ? (
                <Button
                  variant="destructive"
                  loading={create.isPending}
                  disabled={!ready.confirm}
                  onClick={startRun}
                >
                  {t("bk.restore")}
                </Button>
              ) : (
                <Button disabled={!ready[step]} onClick={next}>
                  {t("bk.next")}
                </Button>
              )}
            </>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

/** A restore row, polled every second until it ends. */
function useRestore(orgId: string, id: string | null) {
  return useOpQuery<Restore>(
    "restores.get",
    { org_id: orgId, restore_id: id ?? "" },
    {
      enabled: !!id,
      refetchInterval: (q) => (q.state.data && DONE.has(q.state.data.status) ? false : 1000),
    },
  );
}

function backupLabel(place: BackupPlace, b: Backup) {
  const size = b.processed_bytes != null ? ` · ${formatBytes(b.processed_bytes)}` : "";
  return `${when(b.started_at)} · ${scopeName(place, b)}${size}`;
}

function StepList({ at }: { at: number }) {
  return (
    <ol className="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-meta">
      {STEPS.map((s, i) => (
        <li
          key={s}
          aria-current={i === at ? "step" : undefined}
          className={cn(
            "inline-flex items-center gap-1",
            i === at ? "font-medium text-foreground" : "text-muted-foreground",
          )}
        >
          {i < at ? (
            <Check aria-hidden className="size-3 text-success" />
          ) : (
            <span className="tabular-nums">{i + 1}</span>
          )}
          {t(`bk.step_${s}` as MessageKey)}
        </li>
      ))}
    </ol>
  );
}

function ModeCard({
  value,
  disabled,
  title,
  body,
}: {
  value: string;
  disabled?: boolean;
  title: string;
  body: string;
}) {
  return (
    <Label className="flex items-start gap-3 rounded-xl border p-3 font-normal has-data-checked:border-brand has-data-disabled:opacity-64">
      <Radio value={value} disabled={disabled} className="mt-0.5" />
      <span className="flex flex-col gap-0.5">
        <span className="font-medium text-body">{title}</span>
        <span className="text-meta text-muted-foreground">{body}</span>
      </span>
    </Label>
  );
}

function SwitchRow({
  label,
  hint,
  checked,
  onChange,
}: {
  label: string;
  hint?: string;
  checked: boolean;
  onChange: (v: boolean) => void;
}) {
  return (
    <Field>
      <FieldLabel>
        <Switch checked={checked} onCheckedChange={onChange} />
        {label}
      </FieldLabel>
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}

function Working({ status }: { status: string }) {
  return (
    <p role="status" className="flex items-center gap-2 text-body text-muted-foreground">
      <LoaderCircle aria-hidden className="size-4 animate-spin motion-reduce:animate-none" />
      {t(`bk.status_${status}` as MessageKey)}
    </p>
  );
}

function UploadBox({
  orgId,
  api,
  done,
  onDone,
}: {
  orgId: string;
  api: ReturnType<typeof useApi>;
  done: string;
  onDone: (id: string) => void;
}) {
  const [file, setFile] = useState<File | null>(null);
  const [sent, setSent] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const abort = useRef<AbortController | null>(null);
  useEffect(() => () => abort.current?.abort(), []);
  const id = useId();
  async function start() {
    if (!file) return;
    setBusy(true);
    setError(null);
    abort.current = new AbortController();
    try {
      const u = await api.op<Schemas["BackupsUploadUrlOutput"]>("backups.upload_url", {
        org_id: orgId,
      });
      const r = await uploadChunks(u.url, file, u.max_chunk_bytes, setSent, abort.current.signal);
      onDone(r.backup_id);
    } catch (e) {
      if ((e as Error).name !== "AbortError") setError((e as Error).message);
    } finally {
      setBusy(false);
    }
  }
  const pct = file && file.size > 0 ? Math.round((sent / file.size) * 100) : 0;
  return (
    <div className="flex flex-col gap-3">
      <label
        htmlFor={id}
        className="flex cursor-pointer flex-col items-center gap-2 rounded-xl border border-dashed p-6 text-center text-body hover:bg-muted"
      >
        <FileUp aria-hidden className="size-5 text-muted-foreground" />
        <span className="font-medium">{file ? file.name : t("bk.pick_file")}</span>
        {file && <span className="text-meta text-muted-foreground">{formatBytes(file.size)}</span>}
        <input
          id={id}
          type="file"
          accept=".ketbak"
          className="sr-only"
          disabled={busy}
          onChange={(e) => {
            setFile(e.target.files?.[0] ?? null);
            setSent(0);
          }}
        />
      </label>
      {(busy || sent > 0) && (
        <Progress value={pct} aria-label={t("bk.uploading")}>
          <div className="flex justify-between text-meta text-muted-foreground tabular-nums">
            <span>{done ? t("bk.uploaded") : t("bk.uploading")}</span>
            <span>
              {formatBytes(sent)} / {formatBytes(file?.size ?? 0)}
            </span>
          </div>
          <ProgressTrack>
            <ProgressIndicator />
          </ProgressTrack>
        </Progress>
      )}
      {error && <p className="text-destructive-foreground text-meta">{error}</p>}
      {!done && (
        <div>
          <Button variant="outline" disabled={!file} loading={busy} onClick={start}>
            {t("bk.upload")}
          </Button>
        </div>
      )}
    </div>
  );
}

interface Report {
  scope?: { kind?: string };
  backup?: { id?: string; auth?: string; cut_at?: string };
  schema?: {
    steps?: {
      step: string;
      version?: string | number;
      versions?: unknown[];
      expand_only?: unknown[];
    }[];
  };
  tables?: Record<string, { backup?: number; kept?: number; target_before?: number | null }>;
  counts?: { rows?: number; tables?: number; objects?: number };
  objects?: { restored?: number; bytes?: number; missing?: number };
  config?: { differs?: string[] } | null;
  warnings?: string[];
  mismatches?: unknown[];
  pre_restore_backup_id?: string | null;
}

interface TableRowData {
  path: string;
  backup?: number;
  kept?: number;
  target_before?: number | null;
}

const stepText = (s: NonNullable<NonNullable<Report["schema"]>["steps"]>[number]) => {
  const n = (s.versions ?? s.expand_only ?? []).length;
  if (s.step === "migrate_to") return t("bk.step_migrate_to", { version: String(s.version ?? "") });
  if (s.step === "rollback_to")
    return t("bk.step_rollback_to", { version: String(s.version ?? "") });
  if (s.step === "migrate_up") return t("bk.step_migrate_up", { n });
  if (s.step === "load") return n > 0 ? t("bk.step_load_expand", { n }) : t("bk.step_load");
  return s.step;
};

/** A restore report: totals, warnings and mismatches, schema steps, per-table counts backup vs target. */
export function ReportView({ report }: { report: Record<string, unknown> }) {
  const r = report as Report;
  const rows: TableRowData[] = Object.entries(r.tables ?? {})
    .map(([path, v]) => ({ path, ...v }))
    .sort((a, b) => a.path.localeCompare(b.path));
  const n = (v?: number | null) => (v == null ? "—" : formatNumber(v));
  const columns: Column<TableRowData>[] = [
    {
      id: "path",
      header: t("bk.table"),
      title: (x) => x.path,
      cell: (x) => <span className="truncate font-mono text-mono">{x.path}</span>,
    },
    { id: "backup", header: t("bk.in_backup"), numeric: true, cell: (x) => n(x.backup) },
    { id: "kept", header: t("bk.in_scope"), numeric: true, cell: (x) => n(x.kept) },
    {
      id: "target",
      header: t("bk.in_target"),
      numeric: true,
      cell: (x) => (
        <span
          className={cn(
            x.target_before != null &&
              x.kept != null &&
              x.target_before !== x.kept &&
              "text-warning-foreground",
          )}
        >
          {n(x.target_before)}
        </span>
      ),
    },
  ];
  const differs = r.config?.differs ?? [];
  return (
    <div className="flex flex-col gap-5">
      <FactsList
        facts={[
          { label: t("bk.rows"), value: n(r.counts?.rows) },
          { label: t("bk.tables"), value: n(r.counts?.tables) },
          {
            label: t("bk.part_objects"),
            value: `${n(r.objects?.restored)}${r.objects?.bytes ? ` · ${formatBytes(r.objects.bytes)}` : ""}`,
          },
          ...(r.objects?.missing
            ? [{ label: t("bk.missing_objects"), value: n(r.objects.missing) }]
            : []),
          ...(r.backup?.auth ? [{ label: t("bk.f_auth"), value: authLabel(r.backup.auth) }] : []),
          ...(r.pre_restore_backup_id
            ? [{ label: t("bk.f_pre_restore"), value: r.pre_restore_backup_id, mono: true }]
            : []),
        ]}
      />
      {(r.mismatches ?? []).length > 0 && (
        <Alert variant="error">
          <AlertTitle>
            {t((r.mismatches ?? []).length === 1 ? "bk.mismatches_one" : "bk.mismatches", {
              n: (r.mismatches ?? []).length,
            })}
          </AlertTitle>
          <AlertDescription>{t("bk.mismatches_body")}</AlertDescription>
        </Alert>
      )}
      {(r.warnings ?? []).length > 0 && (
        <Alert variant="warning">
          <AlertTitle>
            {t((r.warnings ?? []).length === 1 ? "bk.warnings_one" : "bk.warnings", {
              n: (r.warnings ?? []).length,
            })}
          </AlertTitle>
          <AlertDescription>
            <ul className="list-disc ps-4">
              {(r.warnings ?? []).map((w) => (
                <li key={w}>{w}</li>
              ))}
            </ul>
          </AlertDescription>
        </Alert>
      )}
      {(r.schema?.steps ?? []).length > 0 && (
        <section className="flex flex-col gap-2">
          <h3 className="text-section">{t("bk.schema_steps")}</h3>
          <ol className="flex flex-col gap-1 text-body">
            {(r.schema?.steps ?? []).map((s, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: steps are positional
              <li key={i} className="flex items-center gap-2">
                <span className="w-4 text-end text-meta text-muted-foreground tabular-nums">
                  {i + 1}
                </span>
                {stepText(s)}
              </li>
            ))}
          </ol>
        </section>
      )}
      <DataGrid
        id="restore-report"
        label={t("bk.report_tables")}
        columns={columns}
        rows={rows}
        rowKey={(x) => x.path}
        controls={false}
        maxHeight="20rem"
      />
      {differs.length > 0 && (
        <Disclosure
          title={t(differs.length === 1 ? "bk.config_differs_one" : "bk.config_differs", {
            n: differs.length,
          })}
        >
          <p className="font-mono text-mono [overflow-wrap:anywhere]">{differs.join(", ")}</p>
        </Disclosure>
      )}
    </div>
  );
}

function RunProgress({
  restore,
  plan,
}: {
  restore?: Restore;
  plan: Record<string, unknown> | null;
}) {
  const status = restore?.status ?? "validating";
  const finished = DONE.has(status);
  const tables = Object.keys(((plan as Report | null)?.tables ?? {}) as object).sort();
  return (
    <div className="flex flex-col gap-5">
      <div className="flex items-center gap-2">
        <BackupStatus status={status} />
        {!finished && <Working status={status} />}
      </div>
      {!finished && (
        <Alert variant="warning">
          <Wrench aria-hidden />
          <AlertTitle>{t("bk.maintenance_during")}</AlertTitle>
          <AlertDescription>{t("bk.maintenance_during_body")}</AlertDescription>
        </Alert>
      )}
      {restore?.error && (
        <Alert variant="error">
          <AlertTitle>{t("bk.failed")}</AlertTitle>
          <AlertDescription className="[overflow-wrap:anywhere]">{restore.error}</AlertDescription>
        </Alert>
      )}
      {restore?.report ? (
        <ReportView report={restore.report} />
      ) : (
        tables.length > 0 && (
          <ul
            aria-label={t("bk.report_tables")}
            className="flex max-h-80 flex-col overflow-auto rounded-xl border"
          >
            {tables.map((p) => (
              <ProgressRow key={p} path={p} state={status === "failed" ? "stopped" : "waiting"} />
            ))}
          </ul>
        )
      )}
    </div>
  );
}

function ProgressRow({ path, state }: { path: string; state: "waiting" | "stopped" }) {
  const icon: ReactNode =
    state === "waiting" ? (
      <LoaderCircle
        aria-hidden
        className="size-3.5 animate-spin text-muted-foreground motion-reduce:animate-none"
      />
    ) : (
      <CircleDashed aria-hidden className="size-3.5 text-muted-foreground" />
    );
  return (
    <li className="flex h-8 items-center gap-2 border-b px-3 last:border-b-0">
      {icon}
      <span className="truncate font-mono text-mono">{path}</span>
    </li>
  );
}
