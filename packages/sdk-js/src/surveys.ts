// In-app surveys (06 §3.5), a lazy chunk with `@ket/ui/survey`: `POST /f/v1/evaluate` with `include: ["surveys"]`
// asks which survey this user may see now (the server applies targeting, the per-user cooldown and answered
// surveys, and serving one starts the cooldown), and the renderer sends the answers as a `ket.feedback` item with
// `source = "survey"` and `metadata: {survey_id, answers}` through `ket.feedback.send`.
import type { Look } from "@ket/ui/feedback";
import {
  type Answer,
  type Answers,
  builtinKit,
  createSurvey,
  nextIndex,
  pathAnswers,
  type SurveyDef,
  type SurveyHandle,
  type SurveyOptions,
} from "@ket/ui/survey";
import type { Ket, KetPluginApi, KetUi, UiDescriptor, UiHandle } from "./types.ts";
import { timeoutSignal } from "./util.ts";

/**
 * A served survey: the renderer's definition plus the env's widget config (look included) and, when a UI Kit
 * template or kit renders it (19 §9.2), their descriptors.
 */
export type ServedSurvey = SurveyDef & {
  feedback_config?: { look?: Look | null };
  ui?: { template?: UiDescriptor; kit?: UiDescriptor };
};

/** The survey this user may see now (at most one), or null. */
export async function check(api: KetPluginApi): Promise<ServedSurvey | null> {
  const st = api.state();
  const o = api.options;
  const res = await fetch(`${st.host}/f/v1/evaluate`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${st.key}`,
      "content-type": "application/json",
      ...(st.userToken && st.appUserId ? { "ket-user-token": st.userToken } : {}),
    },
    signal: timeoutSignal(10_000),
    body: JSON.stringify({
      context: {
        user: { anonymousId: st.anonymousId, ...(st.appUserId ? { appId: st.appUserId } : {}) },
        ...(o.appVersion ? { app: { version: o.appVersion } } : {}),
      },
      keys: [],
      exposures: "none",
      include: ["surveys"],
    }),
  });
  if (!res.ok) throw new Error(`survey check: HTTP ${res.status}`);
  const j = await res.json();
  const s = Array.isArray(j.surveys) ? j.surveys[0] : undefined;
  return s && typeof s.id === "string" && Array.isArray(s.questions) ? s : null;
}

const send = (ket: Ket, s: SurveyDef, answers: Answers) =>
  ket.feedback.send({ message: "", source: "survey", metadata: { survey_id: s.id, answers } });

/** Shows `survey`; the answers go through `ket.feedback.send` (source survey). */
export function show(ket: Ket, survey: ServedSurvey, o: SurveyOptions = {}): SurveyHandle {
  return createSurvey(
    survey,
    { submit: (s: SurveyDef, answers: Answers) => send(ket, s, answers) },
    { envLook: survey.feedback_config?.look ?? null, ...o },
  );
}

/** A survey with a UI Kit template (19 §9.2) renders through the UI loader (`ui`, with custom UIs on); else built in. */
export const open = async (
  ket: Ket,
  survey: ServedSurvey,
  o: SurveyOptions,
  ui?: () => Promise<KetUi>,
): Promise<SurveyHandle> =>
  ui && survey.ui?.template ? showCustom(ket, await ui(), survey, o) : show(ket, survey, o);

const empty = (v: unknown) => v === undefined || v === "" || (Array.isArray(v) && v.length === 0);

/**
 * Shows `survey` with its UI Kit template (19 §9.1): the template gets `{survey, step, answers, kit, error}` and
 * the actions `answer`, `next` (to the next question on the logic path, or `submit` after the last), `back`,
 * `submit` and `dismiss`. The kit is the survey's kit module with `@ket/ui/survey`'s inputs as the fallback for the
 * types it omits. A template that fails to load shows the built-in renderer.
 */
export async function showCustom(
  ket: Ket,
  ui: KetUi,
  survey: ServedSurvey,
  o: SurveyOptions = {},
): Promise<SurveyHandle> {
  const qs = survey.questions;
  const answers: Answers = {};
  const trail: number[] = [];
  let step = 0;
  let error: string | undefined;
  let sent = false;
  let sending = false;
  let builtin: SurveyHandle | undefined;
  let h: UiHandle | undefined;
  const kd = survey.ui?.kit;
  const mod = kd ? await ui.load(kd).catch(() => undefined) : undefined;
  const own = (mod?.default ?? {}) as Record<string, unknown>;
  const kit = { kind: "kit", inputs: {}, custom: {}, ...own, fallback: builtinKit(o.strings) };
  const props = () => ({ survey, step, answers: { ...answers }, kit, error });
  const render = () => h?.update(props());
  o.onStep?.(qs[0]?.id ?? null);

  const actions = {
    answer(id: string, v: unknown) {
      if (empty(v)) delete answers[id];
      else answers[id] = v as Answer;
      error = undefined;
      render();
    },
    async next() {
      const q = qs[step];
      if (q?.required && answers[q.id] === undefined) {
        error = "required";
        render();
        return;
      }
      const j = nextIndex(qs, step, answers);
      if (j < 0) return actions.submit();
      trail.push(step);
      step = j;
      error = undefined;
      o.onStep?.(qs[j].id);
      render();
    },
    back() {
      if (!trail.length) return;
      step = trail.pop() as number;
      o.onStep?.(qs[step].id);
      render();
    },
    async submit() {
      // submit does not close the UI: a double click or a thank-you button must not send twice
      if (sent || sending) return;
      sending = true;
      const out = pathAnswers(qs, answers);
      try {
        await send(ket, survey, out);
      } finally {
        sending = false;
      }
      sent = true;
      o.onSubmit?.(out);
      o.onStep?.(null);
    },
    dismiss() {
      o.onClose?.(sent);
    },
  };

  h = await ui.show(`survey:${survey.id}`, {
    descriptor: survey.ui?.template,
    props: props(),
    actions,
    closeOn: ["dismiss", "close"],
    fallback: () => {
      builtin = show(ket, survey, o);
    },
  });

  return {
    goTo(id) {
      if (builtin) return builtin.goTo(id);
      const i = qs.findIndex((q) => q.id === id);
      if (i < 0 || i === step) return;
      trail.length = 0;
      step = i;
      render();
    },
    close: () => (builtin ? builtin.close() : void h?.close()),
    destroy: () => (builtin ? builtin.destroy() : void h?.close()),
    get answers() {
      return builtin ? builtin.answers : { ...answers };
    },
  };
}
