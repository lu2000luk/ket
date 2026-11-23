// Cards of `/settings/crashes` beyond the attachment limits: the crash.report invocation filter (06 §2.9.1,
// `crash_settings.update` report_filter) and the grouping / ownership rules (06 §2.6, JSON edited in place with a
// dry-run regrouping preview before saving).
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type CrashSettings, type Json, LEVELS, type ReportFilter } from "@/lib/crashes";
import { formatNumber, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";

const DEFAULT_FILTER: ReportFilter = {
  min_level: null,
  new_or_regressed_only: false,
  clients: null,
  max_per_issue_per_minute: 60,
};

export function ReportFilterCard({ envId, editable }: { envId: string; editable: boolean }) {
  const q = useOpQuery<CrashSettings & { report_filter?: ReportFilter }>("crash_settings.get", {
    env_id: envId,
  });
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("crash_settings.filter")}</h2>
        </CardTitle>
        <CardDescription>{t("crash_settings.filter_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : (
          <FilterForm
            key={JSON.stringify(q.data.report_filter ?? null)}
            envId={envId}
            filter={q.data.report_filter ?? DEFAULT_FILTER}
            editable={editable}
          />
        )}
      </CardPanel>
    </Card>
  );
}

function FilterForm({
  envId,
  filter,
  editable,
}: {
  envId: string;
  filter: ReportFilter;
  editable: boolean;
}) {
  const [minLevel, setMinLevel] = useState(filter.min_level ?? "any");
  const [newOnly, setNewOnly] = useState(filter.new_or_regressed_only);
  const [clients, setClients] = useState((filter.clients ?? []).join(", "));
  const [max, setMax] = useState(String(filter.max_per_issue_per_minute));
  const save = useOpMutation<unknown>("crash_settings.update", {
    onSuccess: () => toast.success(t("crash_settings.saved")),
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    const list = clients
      .split(",")
      .map((c) => c.trim())
      .filter(Boolean);
    save.mutate({
      env_id: envId,
      report_filter: {
        min_level: minLevel === "any" ? null : minLevel,
        new_or_regressed_only: newOnly,
        clients: list.length ? list : null,
        max_per_issue_per_minute: Math.max(0, Math.min(10_000, Math.round(Number(max)))),
      },
    });
  }
  return (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      <div className="flex flex-wrap items-end gap-4">
        <Field>
          <FieldLabel>{t("crash_settings.min_level")}</FieldLabel>
          <Choice
            label={t("crash_settings.min_level")}
            value={minLevel}
            options={[
              { value: "any", label: t("crashes.all_levels") },
              ...LEVELS.map((l) => ({ value: l, label: l })),
            ]}
            onChange={setMinLevel}
          />
        </Field>
        <Field className="w-64">
          <FieldLabel>{t("crash_settings.clients")}</FieldLabel>
          <Input
            value={clients}
            disabled={!editable}
            placeholder="server, web"
            onChange={(e) => setClients(e.target.value)}
          />
          <FieldDescription>{t("crash_settings.clients_help")}</FieldDescription>
        </Field>
        <Field className="w-48">
          <FieldLabel>{t("crash_settings.max_per_minute")}</FieldLabel>
          <Input
            type="number"
            min={0}
            max={10_000}
            required
            value={max}
            disabled={!editable}
            onChange={(e) => setMax(e.target.value)}
          />
        </Field>
      </div>
      <Label className="flex items-center gap-2">
        <Switch checked={newOnly} disabled={!editable} onCheckedChange={setNewOnly} />
        {t("crash_settings.new_only")}
      </Label>
      {editable ? (
        <div>
          <Button type="submit" loading={save.isPending}>
            {t("common.save")}
          </Button>
        </div>
      ) : (
        <p className="text-muted-foreground text-sm">{t("crash_settings.read_only")}</p>
      )}
    </form>
  );
}

interface Rules {
  env_id: string;
  fingerprint_rules?: Json[];
  stack_rules?: Json[];
  ownership_rules?: Json[];
  preview?: { sampled: number; would_regroup: number; new_groups: number } | null;
}

const pretty = (v: unknown) => JSON.stringify(v ?? [], null, 2);

/** Parses a JSON array; null with the reason on bad input. */
export function parseRules(text: string): { rules: Json[] | null; error: string | null } {
  try {
    const v = JSON.parse(text.trim() || "[]");
    if (!Array.isArray(v) || !v.every((x) => x && typeof x === "object" && !Array.isArray(x)))
      return { rules: null, error: t("crash_settings.rules_not_array") };
    return { rules: v, error: null };
  } catch (e) {
    return { rules: null, error: (e as Error).message };
  }
}

export function GroupingRules({ envId, editable }: { envId: string; editable: boolean }) {
  const grouping = useOpQuery<Rules>("grouping_rules.get", { env_id: envId });
  const ownership = useOpQuery<Rules>("ownership_rules.get", { env_id: envId });
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("crash_settings.grouping")}</h2>
        </CardTitle>
        <CardDescription>{t("crash_settings.grouping_body")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-6">
        {grouping.isError ? (
          <QueryError error={grouping.error} retry={() => grouping.refetch()} />
        ) : grouping.isPending ? (
          <Skeleton className="h-40 w-full" />
        ) : (
          <GroupingForm
            key={JSON.stringify(grouping.data)}
            envId={envId}
            rules={grouping.data}
            editable={editable}
          />
        )}
        {ownership.isError ? (
          <QueryError error={ownership.error} retry={() => ownership.refetch()} />
        ) : ownership.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : (
          <OwnershipForm
            key={JSON.stringify(ownership.data)}
            envId={envId}
            rules={ownership.data}
            editable={editable}
          />
        )}
      </CardPanel>
    </Card>
  );
}

function GroupingForm({
  envId,
  rules,
  editable,
}: {
  envId: string;
  rules: Rules;
  editable: boolean;
}) {
  const [fp, setFp] = useState(pretty(rules.fingerprint_rules));
  const [stack, setStack] = useState(pretty(rules.stack_rules));
  const [preview, setPreview] = useState<Rules["preview"]>(null);
  const a = parseRules(fp);
  const b = parseRules(stack);
  const save = useOpMutation<Rules>("grouping_rules.update", {
    onSuccess: (r, input) => {
      if (input.dry_run) setPreview(r.preview ?? null);
      else toast.success(t("crash_settings.rules_saved"));
    },
  });
  const ok = !a.error && !b.error;
  const run = (dry_run: boolean) =>
    ok &&
    save.mutate({
      env_id: envId,
      fingerprint_rules: a.rules,
      stack_rules: b.rules,
      ...(dry_run ? { dry_run: true } : {}),
    });
  return (
    <form
      className="flex flex-col gap-3"
      onSubmit={(e) => {
        e.preventDefault();
        run(false);
      }}
    >
      <Field>
        <FieldLabel>{t("crash_settings.fingerprint_rules")}</FieldLabel>
        <Textarea
          className="font-mono text-xs"
          rows={6}
          value={fp}
          readOnly={!editable}
          aria-invalid={a.error ? true : undefined}
          onChange={(e) => setFp(e.target.value)}
        />
        <FieldDescription>{a.error ?? t("crash_settings.fingerprint_help")}</FieldDescription>
      </Field>
      <Field>
        <FieldLabel>{t("crash_settings.stack_rules")}</FieldLabel>
        <Textarea
          className="font-mono text-xs"
          rows={5}
          value={stack}
          readOnly={!editable}
          aria-invalid={b.error ? true : undefined}
          onChange={(e) => setStack(e.target.value)}
        />
        <FieldDescription>{b.error ?? t("crash_settings.stack_help")}</FieldDescription>
      </Field>
      {preview && (
        <p className="text-sm" role="status">
          {t("crash_settings.preview", {
            sampled: formatNumber(preview.sampled),
            moved: formatNumber(preview.would_regroup),
            groups: formatNumber(preview.new_groups),
          })}
        </p>
      )}
      {save.isError && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {errorMessage(save.error)}
        </p>
      )}
      {editable && (
        <div className="flex gap-2">
          <Button
            type="button"
            variant="outline"
            disabled={!ok}
            loading={save.isPending && save.variables?.dry_run === true}
            onClick={() => run(true)}
          >
            {t("crash_settings.preview_go")}
          </Button>
          <Button type="submit" disabled={!ok} loading={save.isPending && !save.variables?.dry_run}>
            {t("common.save")}
          </Button>
        </div>
      )}
    </form>
  );
}

function OwnershipForm({
  envId,
  rules,
  editable,
}: {
  envId: string;
  rules: Rules;
  editable: boolean;
}) {
  const [text, setText] = useState(pretty(rules.ownership_rules));
  const parsed = parseRules(text);
  const save = useOpMutation<Rules>("ownership_rules.update", {
    onSuccess: () => toast.success(t("crash_settings.rules_saved")),
  });
  return (
    <form
      className="flex flex-col gap-3"
      onSubmit={(e) => {
        e.preventDefault();
        if (!parsed.error) save.mutate({ env_id: envId, ownership_rules: parsed.rules });
      }}
    >
      <Field>
        <FieldLabel>{t("crash_settings.ownership_rules")}</FieldLabel>
        <Textarea
          className="font-mono text-xs"
          rows={5}
          value={text}
          readOnly={!editable}
          aria-invalid={parsed.error ? true : undefined}
          onChange={(e) => setText(e.target.value)}
        />
        <FieldDescription>{parsed.error ?? t("crash_settings.ownership_help")}</FieldDescription>
      </Field>
      {save.isError && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {errorMessage(save.error)}
        </p>
      )}
      {editable && (
        <div>
          <Button type="submit" disabled={!!parsed.error} loading={save.isPending}>
            {t("common.save")}
          </Button>
        </div>
      )}
    </form>
  );
}
