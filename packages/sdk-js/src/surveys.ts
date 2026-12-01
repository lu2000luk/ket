// In-app surveys (06 §3.5), a lazy chunk with `@ket/ui/survey`: `POST /f/v1/evaluate` with `include: ["surveys"]`
// asks which survey this user may see now (the server applies targeting, the per-user cooldown and answered
// surveys, and serving one starts the cooldown), and the renderer sends the answers as a `ket.feedback` item with
// `source = "survey"` and `metadata: {survey_id, answers}` through `ket.feedback.send`.
import type { Look } from "@ket/ui/feedback";
import {
  type Answers,
  createSurvey,
  type SurveyDef,
  type SurveyHandle,
  type SurveyOptions,
} from "@ket/ui/survey";
import type { Ket, KetPluginApi } from "./types.ts";
import { timeoutSignal } from "./util.ts";

/** A served survey: the renderer's definition plus the env's widget config (look included). */
export type ServedSurvey = SurveyDef & { feedback_config?: { look?: Look | null } };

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

/** Shows `survey`; the answers go through `ket.feedback.send` (source survey). */
export function show(ket: Ket, survey: ServedSurvey, o: SurveyOptions = {}): SurveyHandle {
  return createSurvey(
    survey,
    {
      submit: (s: SurveyDef, answers: Answers) =>
        ket.feedback.send({
          message: "",
          source: "survey",
          metadata: { survey_id: s.id, answers },
        }),
    },
    { envLook: survey.feedback_config?.look ?? null, ...o },
  );
}
