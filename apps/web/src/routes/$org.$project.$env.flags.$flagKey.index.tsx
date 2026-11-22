// Targeting of a flag in this env (05 §2.1 flag_env_states, §4.4): off variant, prerequisites, individual targets,
// KEX rules, the default rule with its rollout, bucketing and switches. Edits are a draft until "Review and save":
// the review is `flags.dry_run`, the save `flags.update` with the changed fields only.
import { createFileRoute } from "@tanstack/react-router";
import { useCallback, useEffect, useState } from "react";
import { Choice } from "@/components/flags/choice";
import { PrereqEditor } from "@/components/flags/prereq-editor";
import { ReviewDialog } from "@/components/flags/review-dialog";
import { RuleEditor } from "@/components/flags/rule-editor";
import { ServeEditor, serveValid } from "@/components/flags/serve-editor";
import { inlineCount, MAX_INLINE, TargetsEditor } from "@/components/flags/targets-editor";
import { useFlag } from "@/components/flags/use-flag";
import { Alert, AlertAction, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type EnvFlag, type EnvState, editableState, ruleServe, statePatch } from "@/lib/flags";
import type { MessageKey } from "@/lib/i18n";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/")({
  component: Targeting,
});

const BUCKETS = ["user", "anonymous", "usr", "attr"] as const;
const SWITCHES: [keyof EnvState, MessageKey, MessageKey][] = [
  ["track_exposures", "flags.track_exposures", "flags.track_exposures_help"],
  ["allow_user_overrides", "flags.allow_user_overrides", "flags.allow_user_overrides_help"],
  ["allow_script_control", "flags.allow_script_control", "flags.allow_script_control_help"],
  ["hook_enabled", "flags.hook_enabled", "flags.hook_enabled_help"],
];

function Targeting() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  return <Editor key={`${env.id}/${flagKey}`} flag={f} />;
}

function Editor({ flag: f }: { flag: EnvFlag }) {
  const { project, env } = Route.useRouteContext();
  const [draft, setDraft] = useState<EnvState>(() => editableState(f));
  const [base, setBase] = useState(f);
  const [invalid, setInvalid] = useState<Record<string, boolean>>({});
  const [review, setReview] = useState(false);
  const canWrite = can(project, "flags:write") && !f.archived_at;

  const patch = statePatch(base, draft);
  const dirty = Object.keys(patch).length > 0;
  const stale = base.version !== f.version;

  // a newer version from elsewhere replaces a clean draft; a dirty one keeps it and says so
  useEffect(() => {
    if (f.version === base.version) return;
    if (Object.keys(statePatch(base, draft)).length === 0) {
      setBase(f);
      setDraft(editableState(f));
    }
  }, [f, base, draft]);

  const flags = useOpQuery<{ flags: EnvFlag[] }>("flags.list", { env_id: env.id, limit: 200 });
  const update = useOpMutation<EnvFlag>("flags.update", {
    onSuccess: (saved) => {
      setReview(false);
      setBase(saved);
      setDraft(editableState(saved));
      toast.success(t("flags.saved", { env: env.name }));
    },
  });

  const onValidity = useCallback(
    (id: string, ok: boolean) => setInvalid((m) => (m[id] === !ok ? m : { ...m, [id]: !ok })),
    [],
  );
  const set = <K extends keyof EnvState>(k: K, v: EnvState[K]) =>
    setDraft((d) => ({ ...d, [k]: v }));

  const variants = f.variants.map((v) => v.key);
  const bucketKind = draft.bucket_by.startsWith("attr:") ? "attr" : draft.bucket_by;
  const problems = [
    Object.values(invalid).some(Boolean) && t("flags.problem_expr"),
    !draft.rules.every((r) => serveValid(ruleServe(r))) && t("flags.problem_rule_serve"),
    !serveValid(draft.default_serve) && t("flags.problem_default"),
    inlineCount(draft.targets) > MAX_INLINE && t("flags.problem_targets"),
    draft.prerequisites.some((p) => !p.flag || p.variants.length === 0) &&
      t("flags.problem_prereq"),
    draft.bucket_by === "attr:" && t("flags.problem_bucket"),
  ].filter(Boolean) as string[];

  return (
    <fieldset disabled={!canWrite} className="flex min-w-0 flex-col gap-4 pb-20">
      <legend className="sr-only">{t("flags.tab_targeting")}</legend>
      {stale && (
        <Alert variant="warning">
          <AlertTitle>{t("flags.stale_title")}</AlertTitle>
          <AlertDescription>{t("flags.stale_body", { n: f.version })}</AlertDescription>
          <AlertAction>
            <Button
              size="sm"
              variant="outline"
              onClick={() => {
                setBase(f);
                setDraft(editableState(f));
              }}
            >
              {t("flags.stale_reload")}
            </Button>
          </AlertAction>
        </Alert>
      )}
      {!f.enabled && (
        <Alert variant="info">
          <AlertTitle>{t("flags.disabled_title", { env: env.name })}</AlertTitle>
          <AlertDescription>
            {t("flags.disabled_body", { variant: draft.off_variant })}
          </AlertDescription>
        </Alert>
      )}

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.off_variant")}</CardTitle>
          <CardDescription>{t("flags.off_variant_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <Choice
            label={t("flags.off_variant")}
            className="max-w-xs"
            value={draft.off_variant}
            options={variants.map((v) => [v, v])}
            onChange={(v) => set("off_variant", v)}
          />
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.prereqs")}</CardTitle>
          <CardDescription>{t("flags.prereqs_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <PrereqEditor
            flagKey={f.key}
            flags={flags.data?.flags ?? []}
            value={draft.prerequisites}
            onChange={(p) => set("prerequisites", p)}
          />
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.targets")}</CardTitle>
          <CardDescription>{t("flags.targets_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <TargetsEditor
            envId={env.id}
            flagKey={f.key}
            variants={variants}
            targets={draft.targets}
            onChange={(v) => set("targets", v)}
            uploadDisabled={dirty || !canWrite}
          />
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.rules")}</CardTitle>
          <CardDescription>{t("flags.rules_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <RuleEditor
            projectId={project.id}
            rules={draft.rules}
            variants={variants}
            compiled={Object.fromEntries(f.rules.map((r) => [r.id ?? "", r]))}
            onChange={(r) => set("rules", r)}
            onValidity={onValidity}
          />
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.default_rule")}</CardTitle>
          <CardDescription>{t("flags.default_rule_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <ServeEditor
            label={t("flags.default_rule")}
            variants={variants}
            value={draft.default_serve}
            onChange={(s) => set("default_serve", s)}
          />
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.evaluation")}</CardTitle>
          <CardDescription>
            {f.locality === "server"
              ? t("flags.locality_server_help")
              : t("flags.locality_local_help")}
          </CardDescription>
        </CardHeader>
        <CardPanel className="flex flex-col gap-4">
          <div className="flex flex-wrap items-center gap-3">
            <span className="w-40 font-medium text-sm">{t("flags.bucket_by")}</span>
            <Choice
              label={t("flags.bucket_by")}
              className="max-w-xs"
              value={bucketKind}
              options={BUCKETS.map((b) => [b, t(`flags.bucket_${b}` as MessageKey)])}
              onChange={(b) => set("bucket_by", b === "attr" ? "attr:" : b)}
            />
            {bucketKind === "attr" && (
              <Input
                aria-label={t("flags.bucket_attr_path")}
                className="max-w-xs font-mono"
                placeholder="group.company.id"
                value={draft.bucket_by.slice(5)}
                onChange={(e) => set("bucket_by", `attr:${e.target.value.trim()}`)}
              />
            )}
          </div>
          {SWITCHES.map(([k, label, help]) => (
            <Label key={k} className="flex items-start gap-3">
              <Switch checked={draft[k] === true} onCheckedChange={(c) => set(k, c as never)} />
              <span className="flex flex-col">
                <span>{t(label)}</span>
                <span className="text-muted-foreground text-xs">{t(help)}</span>
              </span>
            </Label>
          ))}
        </CardPanel>
      </Card>

      {dirty && canWrite && (
        <section
          aria-label={t("flags.unsaved")}
          className="fixed inset-x-0 bottom-0 z-10 flex items-center gap-3 border-t bg-background px-6 py-3 ps-66"
        >
          <span className="font-medium text-sm">
            {t("flags.unsaved_fields", { fields: Object.keys(patch).join(", ") })}
          </span>
          {problems.length > 0 && (
            <span role="alert" className="text-destructive-foreground text-sm">
              {problems.join(" · ")}
            </span>
          )}
          <div className="ms-auto flex gap-2">
            <Button variant="outline" onClick={() => setDraft(editableState(base))}>
              {t("flags.discard")}
            </Button>
            <Button disabled={problems.length > 0} onClick={() => setReview(true)}>
              {t("flags.review_save")}
            </Button>
          </div>
        </section>
      )}
      <ReviewDialog
        open={review}
        onOpenChange={(o) => {
          setReview(o);
          if (!o) update.reset();
        }}
        title={t("flags.review_title", { key: f.key, env: env.name })}
        envId={env.id}
        envName={env.name}
        production={env.kind === "production"}
        flagKey={f.key}
        preview={{ changes: patch }}
        confirmLabel={t("flags.save_to", { env: env.name })}
        onConfirm={() => update.mutate({ env_id: env.id, key: f.key, ...patch })}
        pending={update.isPending}
        error={update.error}
      />
    </fieldset>
  );
}
