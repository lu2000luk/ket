// AI settings (04 §12, §17.1, §24, §25.6, §13): the environment's logging level, body retention and custom
// redaction patterns, the drain limit for client aborts, media/file/video retention and the satisfaction
// estimator's sampling, and whether new catalog models allow direct access (the project's value plus this env's
// override, OD-57), AI request templating (basic prompts in system text, 04 §15.1: the project's mode plus this
// env's override) and "Store conversations" (04 §9, owner item 3i: the project's value plus this env's override).
// One save bar writes the changed parts (ai_settings.update, ai_satisfaction.update_settings,
// ai_direct_models.set_default, ai_prompts.set_templating, ai_conversations.set_storage).
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { SaveError, SelectField, TextField, ToggleRow } from "@/components/ai/parts";
import { Page, PageHeader, Section } from "@/components/page";
import { SettingsGrid } from "@/components/settings/kit";
import { PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { type AiSettings, intOrNull } from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/settings")({
  component: SettingsPage,
});

interface DirectDefault {
  project: boolean;
  env: boolean | null;
  effective: boolean;
}

type EnvChoice = "inherit" | "on" | "off";

type TemplatingMode = "off" | "on" | "reject";
const TEMPLATING: TemplatingMode[] = ["off", "on", "reject"];
interface Templating {
  project: TemplatingMode;
  env: TemplatingMode | null;
}
const envChoice = (v: boolean | null): EnvChoice => (v == null ? "inherit" : v ? "on" : "off");

interface Satisfaction {
  enabled: boolean;
  judge_sample: number;
  confidence_threshold: number;
}

function SettingsPage() {
  const { project, env } = Route.useRouteContext();
  const s = useOpQuery<AiSettings>("ai_settings.get", { env_id: env.id });
  const sat = useOpQuery<Satisfaction>("ai_satisfaction.get_settings", { env_id: env.id });
  const direct = useOpQuery<DirectDefault>("ai_direct_models.get_default", {
    project_id: project.id,
    env_id: env.id,
  });
  const templating = useOpQuery<Templating>("ai_prompts.get_templating", {
    project_id: project.id,
    env_id: env.id,
  });
  const storage = useOpQuery<DirectDefault>("ai_conversations.get_storage", {
    project_id: project.id,
    env_id: env.id,
  });
  return (
    <Page>
      <PageHeader title={t("ai.settings_title")} />
      {s.isError ? (
        <QueryError error={s.error} retry={() => s.refetch()} className="" />
      ) : s.isPending ||
        sat.isPending ||
        direct.isPending ||
        templating.isPending ||
        storage.isPending ? (
        <PageSkeleton />
      ) : (
        <SettingsForm
          key={env.id}
          settings={s.data}
          satisfaction={sat.data}
          satError={sat.error}
          direct={direct.data}
          templating={templating.data}
          storage={storage.data}
        />
      )}
    </Page>
  );
}

const LEVELS = ["none", "metadata", "full"] as const;
const PATTERN_NAME = /^[A-Z][A-Z0-9_]{0,23}$/;
let patternKey = 0;

function SettingsForm({
  settings: s,
  satisfaction,
  satError,
  direct,
  templating,
  storage,
}: {
  settings: AiSettings;
  satisfaction?: Satisfaction;
  satError: unknown;
  direct?: DirectDefault;
  templating?: Templating;
  storage?: DirectDefault;
}) {
  const { project, env } = Route.useRouteContext();
  const admin = can(project, "ai:admin");
  const [level, setLevel] = useState(s.log_level);
  const [retention, setRetention] = useState(String(s.body_retention_days));
  const [patterns, setPatterns] = useState(() =>
    s.redact_patterns.map((p) => ({ ...p, key: ++patternKey })),
  );
  const [drain, setDrain] = useState(s.drain_max_ms == null ? "" : String(s.drain_max_ms / 1000));
  const [storeMedia, setStoreMedia] = useState(s.store_media);
  const [mediaDays, setMediaDays] = useState(String(s.media_retention_days));
  const [mediaMb, setMediaMb] = useState(String(Math.round(s.media_max_bytes / 1_048_576)));
  const [filesDays, setFilesDays] = useState(
    s.files_retention_days == null ? "" : String(s.files_retention_days),
  );
  const [videoTtl, setVideoTtl] = useState(String(s.video_job_ttl_min));
  const [satOn, setSatOn] = useState(satisfaction?.enabled ?? false);
  const [sample, setSample] = useState(
    satisfaction ? String(Math.round(satisfaction.judge_sample * 1000) / 10) : "",
  );
  const [confidence, setConfidence] = useState(
    satisfaction ? String(satisfaction.confidence_threshold) : "",
  );
  // only the ai_settings fields the user edited are sent (the Op keeps omitted ones), so a concurrent edit of
  // another field by someone else, or a stored value the form cannot show exactly, is not overwritten
  const [changed, setChanged] = useState<ReadonlySet<string>>(new Set());
  const touch = (k: string) => setChanged((c) => (c.has(k) ? c : new Set(c).add(k)));
  const dirty = changed.size > 0;
  const [satDirty, setSatDirty] = useState(false);
  const [projDirect, setProjDirect] = useState(direct?.project ?? false);
  const [envDirect, setEnvDirect] = useState<EnvChoice>(envChoice(direct?.env ?? null));
  const [savedDirect, setSavedDirect] = useState({
    project: direct?.project ?? false,
    env: envChoice(direct?.env ?? null),
  });
  const directDirty = projDirect !== savedDirect.project || envDirect !== savedDirect.env;
  const [projTpl, setProjTpl] = useState<TemplatingMode>(templating?.project ?? "off");
  const [envTpl, setEnvTpl] = useState<TemplatingMode | "inherit">(templating?.env ?? "inherit");
  const [savedTpl, setSavedTpl] = useState({
    project: templating?.project ?? "off",
    env: templating?.env ?? "inherit",
  });
  const tplDirty = projTpl !== savedTpl.project || envTpl !== savedTpl.env;
  const [projStore, setProjStore] = useState(storage?.project ?? true);
  const [envStore, setEnvStore] = useState<EnvChoice>(envChoice(storage?.env ?? null));
  const [savedStore, setSavedStore] = useState({
    project: storage?.project ?? true,
    env: envChoice(storage?.env ?? null),
  });
  const storeDirty = projStore !== savedStore.project || envStore !== savedStore.env;
  const d =
    <T,>(f: (v: T) => void, field?: string) =>
    (v: T) => {
      f(v);
      field ? touch(field) : setSatDirty(true);
    };

  const ret = intOrNull(retention);
  const mDays = intOrNull(mediaDays);
  const mMb = intOrNull(mediaMb);
  const fDays = intOrNull(filesDays);
  const vTtl = intOrNull(videoTtl);
  const drainS = drain.trim() === "" ? 0 : Number(drain);
  const errors = {
    retention: ret == null || ret < 1 || ret > 3650,
    mediaDays: mDays == null || mDays < 1 || mDays > 3650,
    mediaMb: changed.has("media_max_bytes") && (mMb == null || mMb < 1 || mMb > 5120),
    filesDays: fDays === undefined || (fDays != null && fDays > 3650),
    videoTtl: vTtl == null || vTtl < 1 || vTtl > 10_080,
    drain: !Number.isFinite(drainS) || drainS < 0 || drainS > 3600,
    patterns: patterns.some(
      (p) => p.pattern.trim() === "" || (p.name !== "" && !PATTERN_NAME.test(p.name)),
    ),
    sample: satDirty && (!(Number(sample) >= 0) || Number(sample) > 100),
    confidence: satDirty && (!(Number(confidence) >= 0) || Number(confidence) > 1),
  };
  const valid = !Object.values(errors).some(Boolean);

  const save = useOpMutation("ai_settings.update");
  const saveSat = useOpMutation("ai_satisfaction.update_settings");
  const saveDirect = useOpMutation("ai_direct_models.set_default");
  const saveTpl = useOpMutation("ai_prompts.set_templating");
  const saveStore = useOpMutation("ai_conversations.set_storage");
  const pending =
    save.isPending ||
    saveSat.isPending ||
    saveDirect.isPending ||
    saveTpl.isPending ||
    saveStore.isPending;
  const anyDirty = dirty || satDirty || directDirty || tplDirty || storeDirty;
  const saveError =
    save.error ?? saveSat.error ?? saveDirect.error ?? saveTpl.error ?? saveStore.error;

  async function submit() {
    try {
      if (dirty) {
        const all: Record<string, unknown> = {
          log_level: level,
          body_retention_days: ret ?? s.body_retention_days,
          redact_patterns: patterns.map((p) => ({
            ...(p.name ? { name: p.name } : {}),
            pattern: p.pattern,
          })),
          drain_max_ms: Math.round(drainS * 1000),
          store_media: storeMedia,
          media_retention_days: mDays ?? s.media_retention_days,
          media_max_bytes: mMb == null ? s.media_max_bytes : mMb * 1_048_576,
          files_retention_days: fDays ?? 0,
          video_job_ttl_min: vTtl ?? s.video_job_ttl_min,
        };
        await save.mutateAsync({
          env_id: env.id,
          ...Object.fromEntries(Object.entries(all).filter(([k]) => changed.has(k))),
        });
        setChanged(new Set());
      }
      if (satDirty)
        await saveSat.mutateAsync({
          env_id: env.id,
          enabled: satOn,
          judge_sample: Number(sample) / 100,
          confidence_threshold: Number(confidence),
        });
      setSatDirty(false);
      if (projDirect !== savedDirect.project)
        await saveDirect.mutateAsync({ project_id: project.id, enabled: projDirect });
      if (envDirect !== savedDirect.env)
        await saveDirect.mutateAsync({
          project_id: project.id,
          env_id: env.id,
          enabled: envDirect === "inherit" ? null : envDirect === "on",
        });
      setSavedDirect({ project: projDirect, env: envDirect });
      if (projTpl !== savedTpl.project)
        await saveTpl.mutateAsync({ project_id: project.id, mode: projTpl });
      if (envTpl !== savedTpl.env)
        await saveTpl.mutateAsync({
          project_id: project.id,
          env_id: env.id,
          mode: envTpl === "inherit" ? null : envTpl,
        });
      setSavedTpl({ project: projTpl, env: envTpl });
      if (projStore !== savedStore.project)
        await saveStore.mutateAsync({ project_id: project.id, enabled: projStore });
      if (envStore !== savedStore.env)
        await saveStore.mutateAsync({
          project_id: project.id,
          env_id: env.id,
          enabled: envStore === "inherit" ? null : envStore === "on",
        });
      setSavedStore({ project: projStore, env: envStore });
      toast.success(t("ai.settings_saved", { env: env.name }));
    } catch {
      // the error shows in the save bar
    }
  }

  return (
    <form
      className="flex flex-col gap-8"
      onSubmit={(e) => {
        e.preventDefault();
        if (valid && admin) void submit();
      }}
    >
      <SettingsGrid>
        {/* holds the pattern list: a full row */}
        <Section title={t("ai.logging")} description={t("ai.logging_body")} bordered>
          <div className="flex flex-col gap-5 p-4">
            <div className="flex flex-col gap-2">
              <span className="font-medium text-sm" id="log-level">
                {t("ai.log_level")}
              </span>
              <SegmentedControl role="group" aria-labelledby="log-level">
                {LEVELS.map((l) => (
                  <SegmentedControlItem
                    key={l}
                    aria-pressed={level === l}
                    data-pressed={level === l ? "" : undefined}
                    disabled={!admin}
                    onClick={() => d(setLevel, "log_level")(l)}
                  >
                    {t(`ai.log_${l}`)}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
              <p className="text-muted-foreground text-xs">{t(`ai.log_${level}_hint`)}</p>
            </div>
            <TextField
              label={t("ai.body_retention")}
              value={retention}
              type="number"
              onChange={d(setRetention, "body_retention_days")}
              invalid={errors.retention}
              hint={t("ai.body_retention_hint")}
              disabled={!admin}
              className="max-w-64"
            />
            <div className="flex flex-col gap-2">
              <span className="font-medium text-sm">{t("ai.redact_patterns")}</span>
              <p className="text-muted-foreground text-xs">{t("ai.redact_patterns_hint")}</p>
              {patterns.length > 0 && (
                <ul className="flex flex-col gap-2">
                  {patterns.map((p, i) => (
                    <li key={p.key} className="flex items-center gap-2">
                      <Input
                        aria-label={t("ai.pattern_name_of", { n: i + 1 })}
                        className="w-36 font-mono"
                        placeholder="CUSTOM"
                        value={p.name}
                        aria-invalid={(p.name !== "" && !PATTERN_NAME.test(p.name)) || undefined}
                        disabled={!admin}
                        onChange={(e) => {
                          const name = e.target.value.toUpperCase();
                          setPatterns((ps) =>
                            ps.map((x) => (x.key === p.key ? { ...x, name } : x)),
                          );
                          touch("redact_patterns");
                        }}
                      />
                      <Input
                        aria-label={t("ai.pattern_of", { n: i + 1 })}
                        className="min-w-0 flex-1 font-mono"
                        placeholder="ORD-[0-9]{6}"
                        value={p.pattern}
                        aria-invalid={p.pattern.trim() === "" || undefined}
                        disabled={!admin}
                        onChange={(e) => {
                          const pattern = e.target.value;
                          setPatterns((ps) =>
                            ps.map((x) => (x.key === p.key ? { ...x, pattern } : x)),
                          );
                          touch("redact_patterns");
                        }}
                      />
                      <Button
                        type="button"
                        size="icon-sm"
                        variant="ghost"
                        aria-label={t("ai.remove_pattern", { n: i + 1 })}
                        disabled={!admin}
                        onClick={() => {
                          setPatterns((ps) => ps.filter((x) => x.key !== p.key));
                          touch("redact_patterns");
                        }}
                      >
                        <Trash2 aria-hidden />
                      </Button>
                    </li>
                  ))}
                </ul>
              )}
              {admin && patterns.length < 20 && (
                <div>
                  <Button
                    type="button"
                    size="sm"
                    variant="ghost"
                    onClick={() => {
                      setPatterns((ps) => [...ps, { key: ++patternKey, name: "", pattern: "" }]);
                      touch("redact_patterns");
                    }}
                  >
                    <Plus aria-hidden />
                    {t("ai.add_pattern")}
                  </Button>
                </div>
              )}
            </div>
          </div>
        </Section>

        <Section
          data-slot="settings-section"
          title={t("ai.client_abort")}
          description={t("ai.drain_body")}
          bordered
        >
          <div className="p-4">
            <TextField
              label={t("ai.drain_max")}
              value={drain}
              type="number"
              placeholder={t("ai.drain_default")}
              onChange={d(setDrain, "drain_max_ms")}
              invalid={errors.drain}
              disabled={!admin}
              className="max-w-48"
            />
          </div>
        </Section>

        {direct && (
          <Section data-slot="settings-section" title={t("ai.direct_defaults")} bordered>
            <div className="flex flex-col gap-5 p-4">
              <ToggleRow
                label={t("ai.direct_default_project")}
                description={t("ai.direct_default_project_hint")}
                checked={projDirect}
                onChange={setProjDirect}
                disabled={!admin}
              />
              <div className="max-w-64">
                <SelectField
                  label={t("ai.direct_default_env", { env: env.name })}
                  value={envDirect}
                  options={[
                    [
                      "inherit",
                      t("ai.direct_default_inherit", {
                        state: projDirect ? t("ai.on") : t("ai.off"),
                      }),
                    ],
                    ["on", t("ai.on")],
                    ["off", t("ai.off")],
                  ]}
                  onChange={setEnvDirect}
                  disabled={!admin}
                />
              </div>
            </div>
          </Section>
        )}

        {templating && (
          <Section data-slot="settings-section" title={t("ai.templating")} bordered>
            <div className="flex flex-col gap-5 p-4">
              <div className="grid gap-4 sm:grid-cols-2">
                <SelectField
                  label={t("ai.all_envs")}
                  value={projTpl}
                  options={TEMPLATING.map((m): [TemplatingMode, string] => [
                    m,
                    t(`ai.templating_${m}`),
                  ])}
                  onChange={setProjTpl}
                  disabled={!admin}
                />
                <SelectField
                  label={t("ai.direct_default_env", { env: env.name })}
                  value={envTpl}
                  options={[
                    [
                      "inherit",
                      t("ai.direct_default_inherit", { state: t(`ai.templating_${projTpl}`) }),
                    ],
                    ...TEMPLATING.map((m): [TemplatingMode, string] => [
                      m,
                      t(`ai.templating_${m}`),
                    ]),
                  ]}
                  onChange={setEnvTpl}
                  disabled={!admin}
                />
              </div>
              {(envTpl === "inherit" ? projTpl : envTpl) !== "reject" && (
                <p className="text-muted-foreground text-xs">
                  {(envTpl === "inherit" ? projTpl : envTpl) === "on"
                    ? t("ai.templating_on_hint")
                    : t("ai.templating_off_hint")}
                </p>
              )}
            </div>
          </Section>
        )}

        {storage && (
          <Section data-slot="settings-section" title={t("ai.store_conversations")} bordered>
            <div className="flex flex-col gap-5 p-4">
              <ToggleRow
                label={t("ai.store_conversations_project")}
                description={t("ai.store_conversations_hint")}
                checked={projStore}
                onChange={setProjStore}
                disabled={!admin}
              />
              <div className="max-w-64">
                <SelectField
                  label={t("ai.direct_default_env", { env: env.name })}
                  value={envStore}
                  options={[
                    [
                      "inherit",
                      t("ai.direct_default_inherit", {
                        state: projStore ? t("ai.on") : t("ai.off"),
                      }),
                    ],
                    ["on", t("ai.on")],
                    ["off", t("ai.off")],
                  ]}
                  onChange={setEnvStore}
                  disabled={!admin}
                />
              </div>
            </div>
          </Section>
        )}

        <Section data-slot="settings-section" title={t("ai.media_files")} bordered>
          <div className="flex flex-col gap-5 p-4">
            <ToggleRow
              label={t("ai.store_media")}
              description={t("ai.store_media_hint")}
              checked={storeMedia}
              onChange={d(setStoreMedia, "store_media")}
              disabled={!admin}
            />
            <div className="grid gap-4 sm:grid-cols-2">
              <TextField
                label={t("ai.media_retention")}
                value={mediaDays}
                type="number"
                onChange={d(setMediaDays, "media_retention_days")}
                invalid={errors.mediaDays}
                disabled={!admin || !storeMedia}
              />
              <TextField
                label={t("ai.media_max")}
                value={mediaMb}
                type="number"
                onChange={d(setMediaMb, "media_max_bytes")}
                invalid={errors.mediaMb}
                disabled={!admin || !storeMedia}
              />
              <TextField
                label={t("ai.files_retention")}
                value={filesDays}
                type="number"
                optional
                placeholder={t("ai.keep_forever")}
                onChange={d(setFilesDays, "files_retention_days")}
                invalid={errors.filesDays}
                disabled={!admin}
              />
              <TextField
                label={t("ai.video_ttl")}
                value={videoTtl}
                type="number"
                onChange={d(setVideoTtl, "video_job_ttl_min")}
                invalid={errors.videoTtl}
                hint={t("ai.video_ttl_hint")}
                disabled={!admin}
              />
            </div>
          </div>
        </Section>

        <Section data-slot="settings-section" title={t("ai.satisfaction")} bordered>
          {satisfaction ? (
            <div className="flex flex-col gap-5 p-4">
              <ToggleRow
                label={t("ai.satisfaction_enabled")}
                description={t("ai.satisfaction_enabled_hint")}
                checked={satOn}
                onChange={d(setSatOn)}
                disabled={!admin}
              />
              <div className="grid gap-4 sm:grid-cols-2">
                <TextField
                  label={t("ai.judge_sample")}
                  value={sample}
                  onChange={d(setSample)}
                  invalid={errors.sample}
                  hint={t("ai.judge_sample_hint")}
                  disabled={!admin}
                />
                <TextField
                  label={t("ai.confidence_threshold")}
                  value={confidence}
                  onChange={d(setConfidence)}
                  invalid={errors.confidence}
                  hint={t("ai.confidence_threshold_hint")}
                  disabled={!admin}
                />
              </div>
            </div>
          ) : satError ? (
            <QueryError error={satError} className="m-4" />
          ) : (
            <p className="p-4 text-muted-foreground text-sm">{t("ai.loading")}</p>
          )}
        </Section>
      </SettingsGrid>

      {admin && (
        <div className="sticky bottom-0 z-10 flex items-center justify-end gap-3 border-t bg-background/95 py-3 backdrop-blur">
          <div className="me-auto min-w-0">
            {saveError ? (
              <SaveError error={saveError} />
            ) : (
              <span className="text-meta text-muted-foreground">
                {anyDirty ? t("ai.unsaved") : t("ai.all_saved")}
              </span>
            )}
          </div>
          <Button type="submit" disabled={!valid || !anyDirty} loading={pending}>
            {t("ai.save_settings")}
          </Button>
        </div>
      )}
    </form>
  );
}
