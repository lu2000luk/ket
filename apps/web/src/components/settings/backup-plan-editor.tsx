// The backup plan editor (13 §11): scope, destination (backup_target installs, Download, a server folder),
// contents, compression, encryption with a generated passphrase shown once, schedule with a human preview and the
// next 3 runs, GFS retention with the files kept after a year, verification. A drawer; an update sends only the
// fields that changed (one tidy audit row).

import { Link } from "@tanstack/react-router";
import { Download, HardDriveDownload, RefreshCw } from "lucide-react";
import { type FormEvent, type ReactNode, useId, useMemo, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldDescription, FieldError, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import {
  generatePassphrase,
  nextRuns,
  parseCron,
  retentionPreview,
  validZone,
} from "@/lib/backups";
import { locale, type MessageKey, t } from "@/lib/i18n";
import { describeCron } from "@/lib/reports";
import { can } from "@/lib/session";
import { type BackupPlace, type Plan, scopeOfPlace, useTargets } from "./backups";
import { useSave } from "./kit";

type Encryption = "none" | "keyring" | "passphrase" | "keyring+passphrase";

interface Draft {
  name: string;
  /** project page: "" = the whole project, else an env id */
  env: string;
  /** `download`, `local`, `staging` or `int:<id>` */
  dest: string;
  path: string;
  prefix: string;
  analytics: string;
  objects: boolean;
  request_traces: boolean;
  keyring: boolean;
  algo: string;
  level: string;
  encryption: Encryption;
  schedule: string;
  timezone: string;
  keep_last: string;
  daily: string;
  weekly: string;
  monthly: string;
  yearly: string;
  include_manual: boolean;
  after_upload: string;
  deep_cron: string;
  download_ttl_h: string;
  enabled: boolean;
}

const str = (v: unknown, d: string) => (v == null ? d : String(v));

function draftOf(plan: Plan | null, tz: string): Draft {
  const d = (plan?.destination ?? { kind: "download" }) as Record<string, unknown>;
  const inc = (plan?.include ?? {}) as Record<string, unknown>;
  const comp = (plan?.compression ?? {}) as Record<string, unknown>;
  const ret = (plan?.retention ?? {}) as Record<string, unknown>;
  const ver = (plan?.verify ?? {}) as Record<string, unknown>;
  return {
    name: plan?.name ?? "",
    env: plan?.env_id ?? "",
    dest: d.kind === "integration" ? `int:${d.integration_id}` : String(d.kind ?? "download"),
    path: str(d.path, ""),
    prefix: str(d.prefix, ""),
    analytics: str(inc.analytics, "logical"),
    objects: inc.objects !== false,
    request_traces: inc.request_traces === true,
    keyring: inc.keyring === true,
    algo: str(comp.algo, "zstd"),
    level: str(comp.level, "3"),
    encryption: (plan?.encryption as Encryption) ?? "keyring",
    schedule: plan ? (plan.schedule ?? "") : "0 2 * * *",
    timezone: plan?.timezone ?? tz,
    keep_last: str(ret.keep_last, "3"),
    daily: str(ret.daily, "7"),
    weekly: str(ret.weekly, "4"),
    monthly: str(ret.monthly, "6"),
    yearly: str(ret.yearly, "0"),
    include_manual: ret.include_manual === true,
    after_upload: str(ver.after_upload, "header"),
    deep_cron: plan ? str(ver.deep_cron, "") : "0 4 * * 0",
    download_ttl_h: str(plan?.download_ttl_h, "24"),
    enabled: plan?.enabled ?? true,
  };
}

const int = (s: string) => (s.trim() === "" ? 0 : Number(s));

/** The Op fields of a draft (create sends all of them, update only the changed ones). */
function fieldsOf(d: Draft): Record<string, unknown> {
  const destination = d.dest.startsWith("int:")
    ? {
        kind: "integration",
        integration_id: d.dest.slice(4),
        ...(d.prefix.trim() ? { prefix: d.prefix.trim() } : {}),
      }
    : d.dest === "local"
      ? { kind: "local", path: d.path.trim() }
      : { kind: d.dest };
  return {
    name: d.name.trim(),
    destination,
    include: {
      analytics: d.analytics,
      objects: d.objects,
      request_traces: d.request_traces,
      keyring: d.keyring,
    },
    compression: d.algo === "none" ? { algo: "none" } : { algo: d.algo, level: int(d.level) },
    encryption: d.encryption,
    schedule: d.schedule.trim() || null,
    timezone: d.timezone.trim() || "UTC",
    retention: {
      keep_last: int(d.keep_last),
      daily: int(d.daily),
      weekly: int(d.weekly),
      monthly: int(d.monthly),
      yearly: int(d.yearly),
      include_manual: d.include_manual,
    },
    verify: { after_upload: d.after_upload, deep_cron: d.deep_cron.trim() || null },
    download_ttl_h: int(d.download_ttl_h),
    enabled: d.enabled,
  };
}

/** Field errors of a draft by field name (validated before sending; the server checks again). */
export function validate(d: Draft): Record<string, string> {
  const e: Record<string, string> = {};
  if (!d.name.trim()) e.name = t("bk.err_name");
  if (d.dest === "local" && !d.path.trim().startsWith("/")) e.path = t("bk.err_path");
  if (d.schedule.trim() && !parseCron(d.schedule)) e.schedule = t("bk.err_cron");
  if (d.deep_cron.trim() && !parseCron(d.deep_cron)) e.deep_cron = t("bk.err_cron");
  if (!validZone(d.timezone)) e.timezone = t("bk.err_zone");
  const max = d.algo === "gzip" ? 9 : 19;
  if (d.algo !== "none" && !(int(d.level) >= 1 && int(d.level) <= max))
    e.level = t("bk.err_level", { max });
  for (const k of ["keep_last", "daily", "weekly", "monthly", "yearly"] as const)
    if (!/^\d*$/.test(d[k].trim())) e[k] = t("bk.err_count");
  if (!(int(d.download_ttl_h) >= 1 && int(d.download_ttl_h) <= 720))
    e.download_ttl_h = t("bk.err_ttl");
  if (d.keyring && !d.encryption.includes("passphrase")) e.keyring = t("bk.err_keyring");
  return e;
}

export function PlanEditor({
  place,
  plan,
  onClose,
}: {
  place: BackupPlace;
  plan: Plan | null;
  onClose: () => void;
}) {
  const tz = place.project?.timezone ?? Intl.DateTimeFormat().resolvedOptions().timeZone ?? "UTC";
  const initial = useMemo(() => draftOf(plan, tz), [plan, tz]);
  const [d, setD] = useState<Draft>(initial);
  const [touched, setTouched] = useState(false);
  // a new passphrase: generated here, shown once, sent only after "I saved it"
  const [passphrase, setPassphrase] = useState<string | null>(() =>
    !plan?.passphrase_set ? generatePassphrase() : null,
  );
  const [saved, setSaved] = useState(false);
  const targets = useTargets(place);
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setD((x) => ({ ...x, [k]: v }));
  const create = useSave("backup_plans.create", onClose, t("bk.plan_created"));
  const update = useSave("backup_plans.update", onClose);
  const errors = validate(d);
  const withPass = d.encryption.includes("passphrase");
  const sendsPass = withPass && passphrase !== null;
  const blocked = Object.keys(errors).length > 0 || (sendsPass && !saved);
  const instanceAdmin = can(place.org, "instance:admin");
  const install = d.dest.startsWith("int:") ? targets.byId.get(d.dest.slice(4)) : undefined;
  const nativeOk =
    place.kind === "instance" && !!install && (install.kind === "s3" || install.kind === "r2");

  function submit(e: FormEvent) {
    e.preventDefault();
    setTouched(true);
    if (blocked) return;
    const all = fieldsOf(d);
    const pass = sendsPass ? { passphrase } : {};
    if (!plan) {
      create.mutate({ ...scopeOfPlace(place, d.env || undefined), ...all, ...pass });
      return;
    }
    const before = fieldsOf(initial);
    const changes = Object.fromEntries(
      Object.entries(all).filter(([k, v]) => JSON.stringify(v) !== JSON.stringify(before[k])),
    );
    update.mutate({ org_id: place.org.id, plan_id: plan.id, ...changes, ...pass });
  }

  const err = (k: string) => (touched ? errors[k] : undefined);
  const destOptions = [
    ...targets.list.map((i) => ({
      value: `int:${i.id}`,
      label: i.name ?? i.id ?? "",
      icon: kindIcon(i.kind ?? "s3"),
    })),
    { value: "download", label: t("bk.dest_download"), icon: <Download aria-hidden /> },
    ...(instanceAdmin
      ? [{ value: "local", label: t("bk.dest_local"), icon: <HardDriveDownload aria-hidden /> }]
      : []),
  ];
  const envOptions = [
    { value: "", label: t("bk.all_envs") },
    ...(place.project?.environments ?? []).map((e) => ({ value: e.id, label: e.name })),
  ];
  const pending = create.isPending || update.isPending;
  return (
    <SheetPopup size="lg">
        <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col" noValidate>
          <SheetHeader>
            <SheetTitle>{plan ? plan.name : t("bk.new_plan")}</SheetTitle>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-8">
            <Group>
              <Text
                label={t("bk.f_name")}
                value={d.name}
                onChange={(v) => set("name", v)}
                error={err("name")}
                placeholder={t("bk.name_placeholder")}
              />
              {place.kind === "project" && !plan && (
                <Choice
                  label={t("bk.f_scope")}
                  value={d.env}
                  options={envOptions}
                  onChange={(v) => set("env", v)}
                />
              )}
            </Group>

            <Group title={t("bk.g_destination")}>
              <Choice
                label={t("bk.col_destination")}
                value={d.dest}
                options={destOptions}
                onChange={(v) => {
                  set("dest", v);
                  // native analytics needs an s3/r2 install; a new destination starts over at logical
                  if (d.analytics === "native") set("analytics", "logical");
                }}
                hint={
                  targets.list.length === 0 ? (
                    <Link
                      to={`/${place.org.slug}/settings/integrations` as "/"}
                      className="underline underline-offset-2"
                    >
                      {t("bk.add_destination")}
                    </Link>
                  ) : undefined
                }
              />
              {d.dest.startsWith("int:") && (
                <Text
                  label={t("bk.f_prefix")}
                  optional
                  value={d.prefix}
                  onChange={(v) => set("prefix", v)}
                  placeholder="nightly"
                  mono
                />
              )}
              {d.dest === "local" && (
                <Text
                  label={t("bk.f_path")}
                  value={d.path}
                  onChange={(v) => set("path", v)}
                  error={err("path")}
                  placeholder="/var/backups/ket"
                  mono
                />
              )}
              {d.dest === "download" && (
                <Text
                  label={t("bk.f_download_ttl")}
                  value={d.download_ttl_h}
                  onChange={(v) => set("download_ttl_h", v)}
                  error={err("download_ttl_h")}
                  numeric
                  hint={t("bk.download_ttl_hint")}
                />
              )}
            </Group>

            <Group title={t("bk.g_contents")}>
              <Choice
                label={t("bk.f_analytics")}
                value={d.analytics}
                options={[
                  { value: "logical", label: t("bk.analytics_logical") },
                  ...(nativeOk || d.analytics === "native"
                    ? [{ value: "native", label: t("bk.analytics_native") }]
                    : []),
                  { value: "skip", label: t("bk.analytics_skip") },
                ]}
                onChange={(v) => set("analytics", v)}
              />
              <Toggles>
                <Toggle
                  label={t("bk.f_objects")}
                  checked={d.objects}
                  onChange={(v) => set("objects", v)}
                />
                <Toggle
                  label={t("bk.f_request_traces")}
                  checked={d.request_traces}
                  onChange={(v) => set("request_traces", v)}
                />
                <Toggle
                  label={t("bk.f_keyring")}
                  checked={d.keyring}
                  onChange={(v) => set("keyring", v)}
                  error={err("keyring")}
                />
              </Toggles>
            </Group>

            <Group title={t("bk.g_storage")}>
              <Choice
                label={t("bk.f_compression")}
                value={d.algo}
                options={[
                  { value: "zstd", label: "zstd" },
                  { value: "gzip", label: "gzip" },
                  { value: "none", label: t("bk.none") },
                ]}
                onChange={(v) => {
                  set("algo", v);
                  set("level", v === "gzip" ? "6" : "3");
                }}
              />
              {d.algo !== "none" && (
                <Text
                  label={t("bk.f_level")}
                  value={d.level}
                  onChange={(v) => set("level", v)}
                  error={err("level")}
                  numeric
                  hint={t("bk.level_hint", { max: d.algo === "gzip" ? 9 : 19 })}
                />
              )}
              <Choice
                label={t("bk.f_encryption")}
                value={d.encryption}
                options={(["keyring", "passphrase", "keyring+passphrase", "none"] as const).map(
                  (v) => ({
                    value: v,
                    label: t(`bk.enc_${v.replace("+", "_")}` as MessageKey),
                  }),
                )}
                onChange={(v) => set("encryption", v as Encryption)}
                hint={d.encryption === "none" ? t("bk.enc_none_hint") : undefined}
              />
              {withPass && (
                <div className="col-span-full">
                  <PassphraseBox
                    passphrase={passphrase}
                    stored={!!plan?.passphrase_set}
                    saved={saved}
                    onSaved={setSaved}
                    onNew={() => {
                      setPassphrase(generatePassphrase());
                      setSaved(false);
                    }}
                    error={touched && sendsPass && !saved}
                  />
                </div>
              )}
            </Group>

            <Group title={t("bk.g_schedule")}>
              <Text
                label={t("bk.f_schedule")}
                optional
                value={d.schedule}
                onChange={(v) => set("schedule", v)}
                error={err("schedule")}
                placeholder="0 2 * * *"
                mono
                hint={t("bk.cron_hint")}
              />
              <Text
                label={t("bk.f_timezone")}
                value={d.timezone}
                onChange={(v) => set("timezone", v)}
                error={err("timezone")}
                placeholder="UTC"
                mono
              />
              <div className="col-span-full">
                <CronPreview cron={d.schedule} tz={d.timezone} />
              </div>
            </Group>

            <Group title={t("bk.g_retention")}>
              <div className="col-span-full grid grid-cols-2 gap-4 sm:grid-cols-5">
                {(["keep_last", "daily", "weekly", "monthly", "yearly"] as const).map((k) => (
                  <Text
                    key={k}
                    label={t(`bk.ret_${k}` as MessageKey)}
                    value={d[k]}
                    onChange={(v) => set(k, v)}
                    error={err(k)}
                    numeric
                  />
                ))}
              </div>
              <Toggles>
                <Toggle
                  label={t("bk.f_include_manual")}
                  checked={d.include_manual}
                  onChange={(v) => set("include_manual", v)}
                />
              </Toggles>
              <div className="col-span-full">
                <RetentionPreview d={d} />
              </div>
            </Group>

            <Group title={t("bk.g_verify")}>
              <Choice
                label={t("bk.f_after_upload")}
                value={d.after_upload}
                options={(["header", "full", "none"] as const).map((v) => ({
                  value: v,
                  label: t(`bk.after_${v}` as MessageKey),
                }))}
                onChange={(v) => set("after_upload", v)}
              />
              <Text
                label={t("bk.f_deep_cron")}
                optional
                value={d.deep_cron}
                onChange={(v) => set("deep_cron", v)}
                error={err("deep_cron")}
                placeholder="0 4 * * 0"
                mono
                hint={
                  d.deep_cron.trim() && parseCron(d.deep_cron)
                    ? describeCron(d.deep_cron)
                    : t("bk.deep_hint")
                }
              />
            </Group>

            <Toggles>
              <Toggle
                label={t("bk.f_enabled")}
                checked={d.enabled}
                onChange={(v) => set("enabled", v)}
              />
            </Toggles>
          </SheetBody>
          <SheetFooter>
            <Button type="button" variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={pending} disabled={touched && blocked}>
              {plan ? t("common.save") : t("bk.create_plan")}
            </Button>
          </SheetFooter>
        </form>
    </SheetPopup>
  );
}

function Group({ title, children }: { title?: string; children: ReactNode }) {
  return (
    <fieldset className="flex min-w-0 flex-col gap-3">
      {title && <legend className="mb-3 text-section">{title}</legend>}
      <div className="grid gap-4 sm:grid-cols-2">{children}</div>
    </fieldset>
  );
}

function Toggles({ children }: { children: ReactNode }) {
  return <div className="col-span-full flex flex-wrap gap-x-6 gap-y-3">{children}</div>;
}

function Toggle({
  label,
  checked,
  onChange,
  error,
}: {
  label: string;
  checked: boolean;
  onChange: (v: boolean) => void;
  error?: string;
}) {
  return (
    <Field>
      <FieldLabel>
        <Switch checked={checked} onCheckedChange={onChange} />
        {label}
      </FieldLabel>
      {error && <FieldError match>{error}</FieldError>}
    </Field>
  );
}

function Text({
  label,
  value,
  onChange,
  error,
  placeholder,
  hint,
  optional,
  numeric,
  mono,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  error?: string;
  placeholder?: string;
  hint?: ReactNode;
  optional?: boolean;
  numeric?: boolean;
  mono?: boolean;
}) {
  return (
    <Field invalid={!!error}>
      <FieldLabel>
        {label}
        {optional && <span className="font-normal">{t("bk.optional")}</span>}
      </FieldLabel>
      <Input
        value={value}
        inputMode={numeric ? "numeric" : undefined}
        placeholder={placeholder}
        className={mono ? "font-mono" : numeric ? "tabular-nums" : undefined}
        onChange={(e) => onChange(e.target.value)}
        aria-invalid={!!error || undefined}
      />
      {error ? (
        <FieldError match>{error}</FieldError>
      ) : (
        hint && <FieldDescription>{hint}</FieldDescription>
      )}
    </Field>
  );
}

function Choice({
  label,
  value,
  options,
  onChange,
  hint,
}: {
  label: string;
  value: string;
  options: { value: string; label: string; icon?: ReactNode }[];
  onChange: (v: string) => void;
  hint?: ReactNode;
}) {
  const icons = options.some((o) => o.icon);
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Select items={options} value={value} onValueChange={(v) => onChange(String(v ?? ""))}>
        <SelectTrigger aria-label={label}>
          {icons ? <SelectIconValue items={options} /> : <SelectValue />}
        </SelectTrigger>
        <SelectPopup>
          {options.map((o) => (
            <SelectItem key={o.value} value={o.value} icon={o.icon}>
              {o.label}
            </SelectItem>
          ))}
        </SelectPopup>
      </Select>
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}

function PassphraseBox({
  passphrase,
  stored,
  saved,
  onSaved,
  onNew,
  error,
}: {
  passphrase: string | null;
  stored: boolean;
  saved: boolean;
  onSaved: (v: boolean) => void;
  onNew: () => void;
  error: boolean;
}) {
  const id = useId();
  if (passphrase === null)
    return (
      <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border p-3 text-body">
        <span className="text-muted-foreground">
          {t(stored ? "bk.pass_stored" : "bk.pass_none")}
        </span>
        <Button type="button" size="sm" variant="outline" onClick={onNew}>
          <RefreshCw aria-hidden />
          {t("bk.pass_replace")}
        </Button>
      </div>
    );
  return (
    <div className="flex flex-col gap-3 rounded-xl border border-warning/40 bg-warning/8 p-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="font-medium text-body">{t("bk.pass_once")}</span>
        <Button type="button" size="xs" variant="ghost" onClick={onNew}>
          <RefreshCw aria-hidden />
          {t("bk.pass_regenerate")}
        </Button>
      </div>
      <CopyValue
        value={passphrase}
        label={t("bk.passphrase")}
        textClassName="break-all font-mono text-mono"
      />
      <label htmlFor={id} className="flex items-center gap-2 text-body">
        <Checkbox
          id={id}
          checked={saved}
          onCheckedChange={(v) => onSaved(v === true)}
          aria-invalid={error || undefined}
        />
        {t("bk.pass_saved")}
      </label>
      {error && (
        <p className="text-destructive-foreground text-meta">{t("bk.pass_saved_required")}</p>
      )}
    </div>
  );
}

/** The schedule in words and its next three runs on the plan's wall clock. */
export function CronPreview({
  cron,
  tz,
  now = new Date(),
}: {
  cron: string;
  tz: string;
  now?: Date;
}) {
  if (!cron.trim())
    return <p className="text-meta text-muted-foreground">{t("bk.manual_only_hint")}</p>;
  if (!parseCron(cron)) return null;
  const zone = validZone(tz) ? tz : "UTC";
  const runs = nextRuns(cron, zone, now, 3);
  const fmt = new Intl.DateTimeFormat(locale, {
    dateStyle: "medium",
    timeStyle: "short",
    timeZone: zone,
  });
  return (
    <div
      className="flex flex-col gap-1 rounded-xl bg-muted px-3 py-2 text-body"
      data-testid="cron-preview"
    >
      <span className="font-medium">{describeCron(cron)}</span>
      {runs.length > 0 ? (
        <ol className="flex flex-wrap gap-x-4 gap-y-1 text-meta text-muted-foreground tabular-nums">
          {runs.map((r) => (
            <li key={r.getTime()}>{fmt.format(r)}</li>
          ))}
        </ol>
      ) : (
        <span className="text-meta text-muted-foreground">{t("bk.cron_never")}</span>
      )}
    </div>
  );
}

function RetentionPreview({ d }: { d: Draft }) {
  const n = retentionPreview(
    {
      keep_last: int(d.keep_last),
      daily: int(d.daily),
      weekly: int(d.weekly),
      monthly: int(d.monthly),
      yearly: int(d.yearly),
    },
    d.schedule,
    new Date(),
  );
  return (
    <p className="text-meta text-muted-foreground" data-testid="retention-preview">
      {n == null ? t("bk.retention_manual") : t("bk.retention_kept", { n })}
    </p>
  );
}
