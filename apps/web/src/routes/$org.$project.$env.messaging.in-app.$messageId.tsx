// One in-app message (08 `/messaging/in-app/$messageId`, 05 §11.6): kind, trigger, audience (KEX), content with a live
// preview in the SDK's own renderer, frequency, priority, schedule window and, for a survey kind, the survey it places.
// Saving keeps a draft; Publish makes it live, Pause stops serving it, Archive (⋯) retires it for good.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, Plus, X } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { Choice } from "@/components/data/parts";
import { Mono } from "@/components/detail";
import { CodeEditor } from "@/components/editor";
import { KexInput } from "@/components/flags/kex-input";
import { InAppPreview } from "@/components/marketing/in-app-preview";
import { F, label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  formatMs,
  IN_APP_KINDS,
  type InAppButton,
  type InAppKind,
  type InAppMessage,
  type InAppSpec,
  parseDuration,
  STATUS_TONE,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/in-app/$messageId")({
  component: MessagePage,
});

const TRIGGERS = ["event", "screen", "url", "flag", "manual"] as const;
type TriggerKind = (typeof TRIGGERS)[number];
type Trigger = NonNullable<InAppSpec["trigger"]> & { manual?: boolean; variant?: string };

export const triggerKind = (tr: Trigger | undefined): TriggerKind =>
  tr?.screen != null
    ? "screen"
    : tr?.url != null
      ? "url"
      : tr?.flag != null
        ? "flag"
        : tr?.manual
          ? "manual"
          : "event";

const POSITIONS: Partial<Record<InAppKind, string[]>> = {
  banner: ["top", "bottom"],
  slide_in: ["bottom-right", "bottom-left", "top-right", "top-left"],
};

interface Draft {
  kind: InAppKind;
  spec: InAppSpec;
  starts_at: string;
  ends_at: string;
}

const toLocal = (iso: string | null) => {
  if (!iso) return "";
  const d = new Date(iso);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};
const fromLocal = (v: string) => (v ? new Date(v).toISOString() : null);

function MessagePage() {
  const { org, project, env } = useScope();
  const { messageId: key } = Route.useParams();
  const navigate = useNavigate();
  const q = useOpQuery<InAppMessage>("in_app.get", { env_id: env.id, key });
  const m = q.data;
  const [draft, setDraft] = useState<Draft | null>(null);
  const [archiving, setArchiving] = useState(false);
  useEffect(() => {
    if (m && !draft)
      setDraft({
        kind: m.kind,
        spec: m.spec,
        starts_at: toLocal(m.starts_at),
        ends_at: toLocal(m.ends_at),
      });
  }, [m, draft]);
  const save = useSave<InAppMessage>(
    "in_app.update",
    (saved) =>
      setDraft({
        kind: saved.kind,
        spec: saved.spec,
        starts_at: toLocal(saved.starts_at),
        ends_at: toLocal(saved.ends_at),
      }),
    t("mk.saved"),
  );
  const publish = useSave("in_app.publish", undefined, t("mk.published"));
  const pause = useSave("in_app.pause", undefined, t("mk.paused"));
  const archive = useSave(
    "in_app.archive",
    () =>
      navigate({
        to: "/$org/$project/$env/messaging/in-app",
        params: { org: org.slug, project: project.slug, env: env.slug },
      }),
    t("mk.archived"),
  );

  if (!can(project, "messaging:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!m || !draft) return <PageSkeleton />;
  const write = can(project, "messaging:write") && m.status !== "archived";
  const send = can(project, "messaging:send");
  const saved = {
    kind: m.kind,
    spec: m.spec,
    starts_at: toLocal(m.starts_at),
    ends_at: toLocal(m.ends_at),
  };
  const dirty = JSON.stringify(draft) !== JSON.stringify(saved);
  const spec = draft.spec;
  const setSpec = (s: Partial<InAppSpec>) => setDraft({ ...draft, spec: { ...spec, ...s } });
  const content = spec.content ?? {};
  const setContent = (c: Partial<NonNullable<InAppSpec["content"]>>) =>
    setSpec({ content: { ...content, ...c } });
  const rendered = draft.kind !== "survey" && draft.kind !== "custom";
  const base = `/${org.slug}/${project.slug}/${env.slug}`;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("mk.in_app"), href: `${base}/messaging/in-app` },
          { label: content.title || m.key },
        ]}
        title={content.title || m.key}
        meta={
          <>
            <Mono>{m.key}</Mono>
            <StatusBadge tone={STATUS_TONE[m.status]} label={label("status", m.status)} />
            <span className="tabular-nums">v{m.version}</span>
          </>
        }
        actions={
          <>
            {m.status === "live" && write && (
              <Button variant="outline" onClick={() => pause.mutate({ env_id: env.id, key })}>
                {t("mk.pause")}
              </Button>
            )}
            {write && (
              <Button
                variant={m.status === "live" || !send ? "default" : "outline"}
                disabled={!dirty}
                loading={save.isPending}
                onClick={() =>
                  save.mutate({
                    env_id: env.id,
                    key,
                    kind: draft.kind,
                    spec: draft.spec,
                    starts_at: fromLocal(draft.starts_at),
                    ends_at: fromLocal(draft.ends_at),
                  })
                }
              >
                {t("mk.save")}
              </Button>
            )}
            {send && write && m.status !== "live" && (
              <Button
                disabled={dirty}
                loading={publish.isPending}
                onClick={() => publish.mutate({ env_id: env.id, key })}
              >
                {t("mk.publish")}
              </Button>
            )}
          </>
        }
        overflow={
          write
            ? [
                {
                  id: "archive",
                  label: t("mk.archive"),
                  icon: <Archive aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setArchiving(true),
                },
              ]
            : undefined
        }
      />
      <div className="grid min-w-0 gap-6 xl:grid-cols-[minmax(0,1fr)_30rem]">
        <div className="flex min-w-0 flex-col gap-6">
          <Section title={t("mk.message")}>
            <F label={t("mk.kind")}>
              <Choice
                label={t("mk.kind")}
                className="w-full"
                value={draft.kind}
                onChange={(v) => write && setDraft({ ...draft, kind: v as InAppKind })}
                options={IN_APP_KINDS.map((k) => ({ value: k, label: label("kind", k) }))}
              />
            </F>
            {draft.kind === "survey" && <SurveyField spec={spec} setSpec={setSpec} />}
            {rendered && (
              <>
                <F label={t("mk.title")} wide>
                  <Input
                    value={content.title ?? ""}
                    readOnly={!write}
                    onChange={(e) => setContent({ title: e.target.value })}
                  />
                </F>
                <F label={t("mk.body")} wide>
                  <Textarea
                    value={content.body ?? ""}
                    readOnly={!write}
                    rows={3}
                    onChange={(e) => setContent({ body: e.target.value })}
                  />
                </F>
                <F label={t("mk.image")} wide>
                  <Input
                    value={content.image ?? ""}
                    readOnly={!write}
                    placeholder="https://"
                    onChange={(e) => setContent({ image: e.target.value || undefined })}
                  />
                </F>
                {POSITIONS[draft.kind] && (
                  <F label={t("mk.position")}>
                    <Choice
                      label={t("mk.position")}
                      className="w-full"
                      value={content.position ?? POSITIONS[draft.kind]?.[0] ?? ""}
                      onChange={(v) => setContent({ position: v })}
                      options={(POSITIONS[draft.kind] ?? []).map((p) => ({
                        value: p,
                        label: label("pos", p),
                      }))}
                    />
                  </F>
                )}
                <F label={t("mk.dismissible")}>
                  <Switch
                    aria-label={t("mk.dismissible")}
                    checked={content.dismissible !== false}
                    disabled={!write}
                    onCheckedChange={(v) => setContent({ dismissible: v })}
                  />
                </F>
                <Buttons
                  buttons={content.buttons ?? []}
                  write={write}
                  onChange={(b) => setContent({ buttons: b })}
                />
              </>
            )}
            {draft.kind === "custom" && (
              <F label={t("mk.custom_content")} wide>
                <JsonField
                  label={t("mk.custom_content")}
                  value={spec.content ?? {}}
                  onChange={(c) => setSpec({ content: c as InAppSpec["content"] })}
                />
              </F>
            )}
          </Section>
          <Section title={t("mk.targeting")}>
            <TriggerFields
              trigger={(spec.trigger ?? {}) as Trigger}
              write={write}
              onChange={(tr) => setSpec({ trigger: tr })}
            />
            <F label={t("mk.audience")} wide hint={t("mk.audience_hint")}>
              <KexInput
                projectId={project.id}
                label={t("mk.audience")}
                value={spec.audience ?? ""}
                onChange={(v) => setSpec({ audience: v || undefined })}
              />
            </F>
            <F label={t("mk.starts_at")}>
              <Input
                type="datetime-local"
                value={draft.starts_at}
                readOnly={!write}
                onChange={(e) => setDraft({ ...draft, starts_at: e.target.value })}
              />
            </F>
            <F label={t("mk.ends_at")}>
              <Input
                type="datetime-local"
                value={draft.ends_at}
                readOnly={!write}
                onChange={(e) => setDraft({ ...draft, ends_at: e.target.value })}
              />
            </F>
          </Section>
          <Section title={t("mk.frequency")}>
            <F label={t("mk.max_impressions")}>
              <Input
                type="number"
                min={1}
                value={spec.frequency?.max_impressions ?? ""}
                readOnly={!write}
                onChange={(e) =>
                  setSpec({
                    frequency: {
                      ...spec.frequency,
                      max_impressions: e.target.value ? Number(e.target.value) : undefined,
                    },
                  })
                }
              />
            </F>
            <DurationField
              label={t("mk.per_window")}
              ms={spec.frequency?.per_ms}
              write={write}
              onChange={(ms) => setSpec({ frequency: { ...spec.frequency, per_ms: ms } })}
            />
            <F label={t("mk.priority")} hint={t("mk.priority_hint")}>
              <Input
                type="number"
                min={0}
                max={100}
                value={spec.priority ?? ""}
                readOnly={!write}
                onChange={(e) =>
                  setSpec({ priority: e.target.value ? Number(e.target.value) : undefined })
                }
              />
            </F>
            <DurationField
              label={t("mk.delay")}
              ms={spec.delay_ms}
              write={write}
              onChange={(ms) => setSpec({ delay_ms: ms })}
            />
            <F label={t("mk.dismiss_forever")}>
              <Switch
                aria-label={t("mk.dismiss_forever")}
                checked={!!spec.frequency?.dismiss_forever}
                disabled={!write}
                onCheckedChange={(v) =>
                  setSpec({ frequency: { ...spec.frequency, dismiss_forever: v } })
                }
              />
            </F>
          </Section>
        </div>
        <div className="flex min-w-0 flex-col gap-2 xl:sticky xl:top-4 xl:self-start">
          <InAppPreview kind={draft.kind} spec={spec} messageKey={m.key} />
        </div>
      </div>
      <ConfirmDialog
        open={archiving}
        onOpenChange={setArchiving}
        destructive
        title={t("mk.archive_message", { name: m.key })}
        description={t("mk.archive_message_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archive.mutate({ env_id: env.id, key })}
      />
    </Page>
  );
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <Panel className="flex flex-col gap-4 p-5">
      <h2 className="font-medium text-body">{title}</h2>
      <div className="grid gap-4 sm:grid-cols-2">{children}</div>
    </Panel>
  );
}

function SurveyField({
  spec,
  setSpec,
}: {
  spec: InAppSpec;
  setSpec: (s: Partial<InAppSpec>) => void;
}) {
  const { project } = useScope();
  const q = useOpQuery<{ surveys: { id: string; key: string; name: string; archived: boolean }[] }>(
    "surveys.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "surveys:read") },
  );
  const surveys = (q.data?.surveys ?? []).filter((s) => !s.archived);
  const value = spec.survey ?? "";
  return (
    <F label={t("mk.survey")} hint={t("mk.survey_hint")}>
      <Choice
        label={t("mk.survey")}
        className="w-full"
        value={value}
        onChange={(v) => setSpec({ survey: v })}
        options={[
          ...(value && !surveys.some((s) => s.key === value) ? [{ value, label: value }] : []),
          ...surveys.map((s) => ({ value: s.key, label: s.name })),
        ]}
      />
    </F>
  );
}

function TriggerFields({
  trigger,
  write,
  onChange,
}: {
  trigger: Trigger;
  write: boolean;
  onChange: (tr: Trigger) => void;
}) {
  const kind = triggerKind(trigger);
  const value = kind === "manual" ? "" : String(trigger[kind] ?? "");
  const placeholder = {
    event: "$pageview",
    screen: "Checkout",
    url: "/pricing*",
    flag: "new-nav",
    manual: "",
  }[kind];
  return (
    <>
      <F label={t("mk.trigger")}>
        <Choice
          label={t("mk.trigger")}
          className="w-full"
          value={kind}
          onChange={(v) =>
            write && onChange(v === "manual" ? { manual: true } : { [v]: "", where: trigger.where })
          }
          options={TRIGGERS.map((k) => ({ value: k, label: label("trigger", k) }))}
        />
      </F>
      {kind !== "manual" && (
        <F label={label("trigger", kind)}>
          <Input
            value={value}
            readOnly={!write}
            className="font-mono"
            placeholder={placeholder}
            onChange={(e) => onChange({ ...trigger, [kind]: e.target.value })}
          />
        </F>
      )}
      {kind === "flag" && (
        <F label={t("mk.variant")}>
          <Input
            value={trigger.variant ?? ""}
            readOnly={!write}
            className="font-mono"
            onChange={(e) => onChange({ ...trigger, variant: e.target.value })}
          />
        </F>
      )}
      {kind !== "manual" && kind !== "flag" && (
        <F label={t("mk.where")} wide hint={t("mk.where_hint")}>
          <Input
            value={trigger.where ?? ""}
            readOnly={!write}
            className="font-mono"
            placeholder="ctx.path.startsWith('/billing')"
            onChange={(e) => onChange({ ...trigger, where: e.target.value || undefined })}
          />
        </F>
      )}
    </>
  );
}

function DurationField({
  label: l,
  ms,
  write,
  onChange,
}: {
  label: string;
  ms: number | undefined;
  write: boolean;
  onChange: (ms: number | undefined) => void;
}) {
  const [text, setText] = useState(formatMs(ms) ?? "");
  const bad = text.trim() !== "" && parseDuration(text) == null;
  return (
    <F label={l} hint={bad ? t("mk.bad_duration") : undefined}>
      <Input
        value={text}
        readOnly={!write}
        placeholder="7d"
        className="font-mono"
        aria-invalid={bad || undefined}
        onChange={(e) => {
          setText(e.target.value);
          const v = parseDuration(e.target.value);
          if (e.target.value.trim() === "") onChange(undefined);
          else if (v != null) onChange(v);
        }}
      />
    </F>
  );
}

const ACTIONS = ["dismiss", "url", "event"] as const;

function Buttons({
  buttons,
  write,
  onChange,
}: {
  buttons: InAppButton[];
  write: boolean;
  onChange: (b: InAppButton[]) => void;
}) {
  const set = (i: number, b: InAppButton) => onChange(buttons.map((x, j) => (j === i ? b : x)));
  return (
    <fieldset className="flex flex-col gap-2 sm:col-span-2">
      <legend className="mb-2 font-medium text-body">{t("mk.buttons")}</legend>
      {buttons.map((b, i) => {
        const type = (b.action?.type ?? "dismiss") as (typeof ACTIONS)[number];
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: buttons are positional
          <div key={i} className="flex flex-wrap items-center gap-2">
            <Input
              aria-label={t("mk.button_label")}
              value={b.label}
              readOnly={!write}
              className="w-36"
              onChange={(e) => set(i, { ...b, label: e.target.value })}
            />
            <Choice
              label={t("mk.button_action")}
              value={type}
              onChange={(v) => set(i, { ...b, action: { type: v } })}
              options={ACTIONS.map((a) => ({ value: a, label: label("action", a) }))}
            />
            {type !== "dismiss" && (
              <Input
                aria-label={type === "url" ? t("mk.action_url") : t("mk.action_event")}
                value={String((type === "url" ? b.action?.url : b.action?.event) ?? "")}
                readOnly={!write}
                className="min-w-40 flex-1 font-mono"
                placeholder={type === "url" ? "/upgrade" : "upgrade_clicked"}
                onChange={(e) => set(i, { ...b, action: { type, [type]: e.target.value } })}
              />
            )}
            {write && (
              <Button
                size="icon-sm"
                variant="ghost"
                // one column for every row's remove, whatever fields the action shows
                className="ms-auto"
                aria-label={t("mk.remove_button", { label: b.label })}
                onClick={() => onChange(buttons.filter((_, j) => j !== i))}
              >
                <X aria-hidden />
              </Button>
            )}
          </div>
        );
      })}
      {write && buttons.length < 2 && (
        <Button
          size="sm"
          variant="ghost"
          className="self-start"
          onClick={() => onChange([...buttons, { label: "", action: { type: "dismiss" } }])}
        >
          <Plus aria-hidden />
          {t("mk.add_button")}
        </Button>
      )}
    </fieldset>
  );
}

function JsonField({
  label: l,
  value,
  onChange,
}: {
  label: string;
  value: unknown;
  onChange: (v: unknown) => void;
}) {
  const [text, setText] = useState(JSON.stringify(value, null, 2));
  const [bad, setBad] = useState(false);
  return (
    <>
      <CodeEditor
        label={l}
        language="json"
        value={text}
        grow={{ min: 160, max: 480 }}
        onChange={(v) => {
          setText(v);
          try {
            onChange(JSON.parse(v));
            setBad(false);
          } catch {
            setBad(true);
          }
        }}
      />
      {bad && <p className="text-meta text-destructive-foreground">{t("mk.bad_json")}</p>}
    </>
  );
}
