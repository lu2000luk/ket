// `/settings/feedback` (08 §2.5, 06 §3.6): the configurable sentiment options edited as the project default with a
// per-env "override this list" toggle (whole list; clearing returns to the project default; the effective source is
// shown), the widget fields (project default), AI triage for this env (06 §3.4) and the widget setup snippet.
// All through feedback_settings.get / feedback_settings.update.
import { createFileRoute, Link } from "@tanstack/react-router";
import { useState } from "react";
import { OptionsEditor } from "@/components/feedback/parts";
import {
  CodeBlock,
  ConfirmButton,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { useOpQuery } from "@/lib/api";
import {
  BUILTIN_OPTIONS,
  cleanOptions,
  type FeedbackSettings,
  type SentimentOption,
  validateOptions,
} from "@/lib/feedback";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/feedback")({
  head: () => ({ meta: [{ title: `${t("fb.settings")} · Ket` }] }),
  component: FeedbackSettingsPage,
});

function FeedbackSettingsPage() {
  const { project, env } = Route.useRouteContext();
  const projectQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
  });
  const envQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
    env_id: env.id,
  });
  if (!can(project, "feedback:read")) return <NoAccess />;
  const writable = can(project, "feedback:write");
  return (
    <SettingsPage title={t("fb.settings")} description={t("fb.settings_body")}>
      <Section title={t("fb.sentiment_options")} description={t("fb.sentiment_options_body")}>
        <Loaded q={projectQ}>
          {(p) => (
            <Loaded q={envQ}>{(e) => <SentimentSection p={p} e={e} writable={writable} />}</Loaded>
          )}
        </Loaded>
      </Section>
      <Section title={t("fb.widget")} description={t("fb.widget_body")}>
        <Loaded q={projectQ}>
          {(p) => (
            <OpSettings
              value={p.effective as Record<string, unknown>}
              update="feedback_settings.update"
              input={{ project_id: project.id }}
              canWrite={writable}
              fields={[
                { name: "kinds", label: t("fb.kinds"), kind: "lines", help: t("fb.kinds_help") },
                { name: "email_field", label: t("fb.email_field"), kind: "bool" },
                { name: "screenshots", label: t("fb.screenshots"), kind: "bool" },
                {
                  name: "consent_text",
                  label: t("fb.consent_text"),
                  kind: "textarea",
                  nullable: true,
                  help: t("fb.consent_text_help"),
                },
                {
                  name: "survey_cooldown_days",
                  label: t("fb.cooldown"),
                  kind: "number",
                  min: 0,
                  max: 365,
                  step: 1,
                  help: t("fb.cooldown_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section
        title={t("fb.ai_triage_env", { env: env.name })}
        description={t("fb.ai_triage_body")}
      >
        <Loaded q={envQ}>
          {(e) => (
            <OpSettings
              value={e.effective as Record<string, unknown>}
              update="feedback_settings.update"
              input={{ project_id: project.id, env_id: env.id }}
              canWrite={writable}
              fields={[
                {
                  name: "ai_triage",
                  label: t("fb.ai_triage_on"),
                  kind: "bool",
                  help: t("fb.ai_triage_help"),
                },
                {
                  name: "ai_triage_daily_cap",
                  label: t("fb.daily_cap"),
                  kind: "number",
                  min: 0,
                  max: 1_000_000,
                  step: 1,
                  help: t("fb.daily_cap_help"),
                },
                {
                  name: "cluster_threshold",
                  label: t("fb.cluster_threshold"),
                  kind: "number",
                  min: 0.5,
                  max: 0.99,
                  help: t("fb.cluster_threshold_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section title={t("fb.setup")} description={t("fb.setup_body")}>
        <Setup />
      </Section>
    </SettingsPage>
  );
}

const SOURCE: Record<FeedbackSettings["source"], MessageKey> = {
  env: "fb.source_env",
  project: "fb.source_project",
  builtin: "fb.source_builtin",
};

function SentimentSection({
  p,
  e,
  writable,
}: {
  p: FeedbackSettings;
  e: FeedbackSettings;
  writable: boolean;
}) {
  const { env } = Route.useRouteContext();
  const overridden = Array.isArray(e.stored.sentiment_options);
  const [scope, setScope] = useState<"project" | "env">(overridden ? "env" : "project");
  const projectList = p.effective.sentiment_options ?? BUILTIN_OPTIONS;
  return (
    <div className="flex flex-col gap-4">
      <p className="flex flex-wrap items-center gap-2 text-sm">
        {t("fb.effective_in", { env: env.name })}
        <Badge variant={e.source === "builtin" ? "outline" : "info"}>{t(SOURCE[e.source])}</Badge>
      </p>
      <div className="flex flex-wrap gap-2">
        <Button
          size="sm"
          variant={scope === "project" ? "default" : "outline"}
          aria-pressed={scope === "project"}
          onClick={() => setScope("project")}
        >
          {t("fb.scope_project")}
        </Button>
        <Button
          size="sm"
          variant={scope === "env" ? "default" : "outline"}
          aria-pressed={scope === "env"}
          onClick={() => setScope("env")}
        >
          {t("fb.scope_env", { env: env.name })}
        </Button>
      </div>
      {scope === "project" ? (
        <OptionsForm
          key={`p:${JSON.stringify(p.stored.sentiment_options ?? null)}`}
          initial={projectList}
          stored={!!p.stored.sentiment_options}
          envId={undefined}
          writable={writable}
        />
      ) : (
        <EnvOverride
          key={`e:${JSON.stringify(e.stored.sentiment_options ?? null)}`}
          e={e}
          projectList={projectList}
          writable={writable}
        />
      )}
    </div>
  );
}

function EnvOverride({
  e,
  projectList,
  writable,
}: {
  e: FeedbackSettings;
  projectList: SentimentOption[];
  writable: boolean;
}) {
  const { project, env } = Route.useRouteContext();
  const stored = e.stored.sentiment_options;
  const [on, setOn] = useState(Array.isArray(stored));
  const clear = useSave("feedback_settings.update");
  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-start gap-3">
        <Switch
          aria-label={t("fb.override_for", { env: env.name })}
          checked={on}
          disabled={!writable || clear.isPending}
          onCheckedChange={(c) => setOn(c)}
        />
        <div className="flex flex-col gap-1 text-sm">
          <span aria-hidden>{t("fb.override_for", { env: env.name })}</span>
          <span className="text-muted-foreground text-xs">
            {t("fb.override_help", { env: env.name })}
          </span>
        </div>
      </div>
      {on ? (
        <OptionsForm
          initial={stored ?? projectList}
          stored={Array.isArray(stored)}
          envId={env.id}
          writable={writable}
        />
      ) : Array.isArray(stored) ? (
        // switched off with an override stored: clearing it is the save
        writable && (
          <div>
            <ConfirmButton
              label={t("fb.clear_override")}
              title={t("fb.clear_override_title", { env: env.name })}
              description={t("fb.clear_override_body")}
              confirmLabel={t("fb.clear_override")}
              pending={clear.isPending}
              onConfirm={() =>
                clear.mutate({ project_id: project.id, env_id: env.id, sentiment_options: null })
              }
            />
          </div>
        )
      ) : (
        <p className="text-muted-foreground text-sm">{t("fb.uses_project")}</p>
      )}
    </div>
  );
}

function OptionsForm({
  initial,
  stored,
  envId,
  writable,
}: {
  initial: SentimentOption[];
  /** this scope stores a list (a reset is possible) */
  stored: boolean;
  envId: string | undefined;
  writable: boolean;
}) {
  const { project } = Route.useRouteContext();
  const [opts, setOpts] = useState<SentimentOption[]>(() => initial.map((o) => ({ ...o })));
  const save = useSave("feedback_settings.update");
  const reset = useSave("feedback_settings.update");
  const scope = { project_id: project.id, ...(envId ? { env_id: envId } : {}) };
  const invalid = validateOptions(opts).length > 0;
  const changed = JSON.stringify(cleanOptions(opts)) !== JSON.stringify(cleanOptions(initial));
  return (
    <div className="flex flex-col gap-4">
      <OptionsEditor
        label={envId ? t("fb.env_options") : t("fb.project_options")}
        value={opts}
        onChange={setOpts}
        disabled={!writable}
      />
      <p className="text-muted-foreground text-xs">{t("fb.history_note")}</p>
      {writable && (
        <div className="flex flex-wrap gap-2">
          <Button
            loading={save.isPending}
            disabled={invalid || (!changed && stored)}
            onClick={() => save.mutate({ ...scope, sentiment_options: cleanOptions(opts) })}
          >
            {envId ? t("fb.save_override") : t("fb.save_options")}
          </Button>
          {!envId && stored && (
            <ConfirmButton
              variant="outline"
              label={t("fb.reset_builtin")}
              title={t("fb.reset_builtin_title")}
              description={t("fb.reset_builtin_body")}
              pending={reset.isPending}
              onConfirm={() => reset.mutate({ ...scope, sentiment_options: null })}
            />
          )}
        </div>
      )}
    </div>
  );
}

function Setup() {
  const params = Route.useParams();
  const host = typeof window === "undefined" ? "https://ket.example.com" : window.location.origin;
  // code, not UI text: packages/sdk-js README "Feedback" and packages/sdk-react
  const js = [
    'import { init } from "@ket/js";',
    "",
    `const ket = init("ket_pk_…", {`,
    `  host: "${host}",`,
    "  feedback: { widget: { trigger: true }, crashDialog: true },",
    "});",
    "",
    "// or open it from your own button",
    'document.querySelector("#feedback")?.addEventListener("click", () => ket.feedback.open());',
  ].join("\n");
  const react = [
    'import { FeedbackButton } from "@ket/react";',
    "",
    "// inside <KetProvider>",
    "<FeedbackButton>Feedback</FeedbackButton>",
  ].join("\n");
  const send = [
    "await ket.feedback.send({",
    '  message: "Coupon field does nothing",',
    '  kind: "bug",',
    '  sentiment: "negative", // a configured option value',
    "});",
  ].join("\n");
  return (
    <div className="flex flex-col gap-4">
      <p className="text-sm">
        {t("fb.setup_key")}{" "}
        <Link
          to="/$org/settings/api-keys"
          params={{ org: params.org }}
          className="underline underline-offset-2"
        >
          {t("fb.api_keys")}
        </Link>
      </p>
      <CodeBlock label={t("fb.snippet_js")} text={js} />
      <CodeBlock label={t("fb.snippet_react")} text={react} />
      <CodeBlock label={t("fb.snippet_send")} text={send} />
      <p className="text-muted-foreground text-xs">{t("fb.setup_mask")}</p>
    </div>
  );
}
