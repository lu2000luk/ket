// AI settings (04 §12, §17.1, §24, §25.6, §13): the environment's logging level, body retention and custom
// redaction patterns, the drain limit for client aborts, media/file/video retention and the satisfaction
// estimator's sampling. One save bar writes the changed parts (ai_settings.update, ai_satisfaction.update_settings).
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { SaveError, TextField, ToggleRow } from "@/components/ai/parts";
import { Page, PageHeader, Section } from "@/components/page";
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

interface Satisfaction {
  enabled: boolean;
  judge_sample: number;
  confidence_threshold: number;
}

function SettingsPage() {
  const { env } = Route.useRouteContext();
  const s = useOpQuery<AiSettings>("ai_settings.get", { env_id: env.id });
  const sat = useOpQuery<Satisfaction>("ai_satisfaction.get_settings", { env_id: env.id });
  return (
    <Page width="form">
      <PageHeader
        title={t("ai.settings_title")}
        description={t("ai.settings_subtitle", { env: env.name })}
      />
      {s.isError ? (
        <QueryError error={s.error} retry={() => s.refetch()} className="" />
      ) : s.isPending || sat.isPending ? (
        <PageSkeleton />
      ) : (
        <SettingsForm
          key={JSON.stringify([s.data, sat.data])}
          settings={s.data}
          satisfaction={sat.data}
          satError={sat.error}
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
}: {
  settings: AiSettings;
  satisfaction?: Satisfaction;
  satError: unknown;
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
  const [dirty, setDirty] = useState(false);
  const [satDirty, setSatDirty] = useState(false);
  const d =
    <T,>(f: (v: T) => void, sat = false) =>
    (v: T) => {
      f(v);
      sat ? setSatDirty(true) : setDirty(true);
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
    mediaMb: mMb == null || mMb < 1 || mMb > 5120,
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
  const pending = save.isPending || saveSat.isPending;

  async function submit() {
    try {
      if (dirty)
        await save.mutateAsync({
          env_id: env.id,
          log_level: level,
          body_retention_days: ret ?? s.body_retention_days,
          redact_patterns: patterns.map((p) => ({
            ...(p.name ? { name: p.name } : {}),
            pattern: p.pattern,
          })),
          drain_max_ms: Math.round(drainS * 1000),
          store_media: storeMedia,
          media_retention_days: mDays ?? s.media_retention_days,
          media_max_bytes: (mMb ?? 512) * 1_048_576,
          files_retention_days: fDays ?? 0,
          video_job_ttl_min: vTtl ?? s.video_job_ttl_min,
        });
      if (satDirty)
        await saveSat.mutateAsync({
          env_id: env.id,
          enabled: satOn,
          judge_sample: Number(sample) / 100,
          confidence_threshold: Number(confidence),
        });
      setDirty(false);
      setSatDirty(false);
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
                  onClick={() => d(setLevel)(l)}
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
            onChange={d(setRetention)}
            invalid={errors.retention}
            hint={t("ai.body_retention_hint")}
            disabled={!admin}
            className="max-w-80"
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
                        setPatterns((ps) => ps.map((x) => (x.key === p.key ? { ...x, name } : x)));
                        setDirty(true);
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
                        setDirty(true);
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
                        setDirty(true);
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
                    setDirty(true);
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

      <Section title={t("ai.client_abort")} description={t("ai.drain_body")} bordered>
        <div className="p-4">
          <TextField
            label={t("ai.drain_max")}
            value={drain}
            type="number"
            placeholder="300"
            onChange={d(setDrain)}
            invalid={errors.drain}
            hint={t("ai.drain_max_hint")}
            disabled={!admin}
            className="max-w-80"
          />
        </div>
      </Section>

      <Section title={t("ai.media_files")} description={t("ai.media_files_body")} bordered>
        <div className="flex flex-col gap-5 p-4">
          <ToggleRow
            label={t("ai.store_media")}
            description={t("ai.store_media_hint")}
            checked={storeMedia}
            onChange={d(setStoreMedia)}
            disabled={!admin}
          />
          <div className="grid gap-4 sm:grid-cols-2">
            <TextField
              label={t("ai.media_retention")}
              value={mediaDays}
              type="number"
              onChange={d(setMediaDays)}
              invalid={errors.mediaDays}
              disabled={!admin || !storeMedia}
            />
            <TextField
              label={t("ai.media_max")}
              value={mediaMb}
              type="number"
              onChange={d(setMediaMb)}
              invalid={errors.mediaMb}
              disabled={!admin || !storeMedia}
            />
            <TextField
              label={t("ai.files_retention")}
              value={filesDays}
              type="number"
              optional
              placeholder={t("ai.keep_forever")}
              onChange={d(setFilesDays)}
              invalid={errors.filesDays}
              hint={t("ai.files_retention_hint")}
              disabled={!admin}
            />
            <TextField
              label={t("ai.video_ttl")}
              value={videoTtl}
              type="number"
              onChange={d(setVideoTtl)}
              invalid={errors.videoTtl}
              hint={t("ai.video_ttl_hint")}
              disabled={!admin}
            />
          </div>
        </div>
      </Section>

      <Section title={t("ai.satisfaction")} description={t("ai.satisfaction_body")} bordered>
        {satisfaction ? (
          <div className="flex flex-col gap-5 p-4">
            <ToggleRow
              label={t("ai.satisfaction_enabled")}
              description={t("ai.satisfaction_enabled_hint")}
              checked={satOn}
              onChange={d(setSatOn, true)}
              disabled={!admin}
            />
            <div className="grid gap-4 sm:grid-cols-2">
              <TextField
                label={t("ai.judge_sample")}
                value={sample}
                onChange={d(setSample, true)}
                invalid={errors.sample}
                hint={t("ai.judge_sample_hint")}
                disabled={!admin}
              />
              <TextField
                label={t("ai.confidence_threshold")}
                value={confidence}
                onChange={d(setConfidence, true)}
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

      {admin && (
        <div className="sticky bottom-0 z-10 -mx-4 flex items-center justify-end gap-3 border-t bg-background/95 px-4 py-3 backdrop-blur lg:-mx-6 lg:px-6">
          <div className="me-auto min-w-0">
            {save.error || saveSat.error ? (
              <SaveError error={save.error ?? saveSat.error} />
            ) : (
              <span className="text-meta text-muted-foreground">
                {dirty || satDirty ? t("ai.unsaved") : t("ai.all_saved")}
              </span>
            )}
          </div>
          <Button type="submit" disabled={!valid || !(dirty || satDirty)} loading={pending}>
            {t("ai.save_settings")}
          </Button>
        </div>
      )}
    </form>
  );
}
