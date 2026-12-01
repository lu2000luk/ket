// Feedback submission (06 §3.1, §3.2), a lazy chunk: one `ket.feedback` item (plus the screenshot as an
// `attachment` item it names) in an envelope to `POST /i/v1/envelope`, and the widget config from
// `GET /i/v1/feedback/config` (06 §3.6; the browser's HTTP cache honours its ETag and `max-age=60`).
// Identifiers (`user`, `session_id`, the user token) go only when consent is granted, as for crashes; the server
// applies the consent bits of the envelope header again. Sends are not queued: the caller (the widget) shows the
// error and the user retries.
import {
  DEFAULT_CONFIG,
  type FeedbackConfig,
  FeedbackError,
  type FeedbackInput,
  type FeedbackResult,
} from "@ket/ui/feedback";
import { cleanUrl } from "./autocapture/url.ts";
import type { KetPluginApi } from "./types.ts";
import { byteLen, LIB_VERSION, timeoutSignal, uuidv7 } from "./util.ts";

const EXT: Record<string, string> = {
  "image/webp": "webp",
  "image/png": "png",
  "image/jpeg": "jpg",
};

/** The `ket.feedback` item of 06 §3.2 (undefined fields are left out by `JSON.stringify`). */
export function item(api: KetPluginApi, f: FeedbackInput, screenshot?: string) {
  const st = api.state();
  const o = api.options;
  const ts = api.now();
  const l = f.links ?? {};
  const granted = st.consent === "granted";
  return {
    feedback_id: uuidv7(ts),
    timestamp: ts,
    kind: f.kind,
    sentiment: f.sentiment,
    rating: f.rating,
    rating_scale: f.rating === undefined ? undefined : f.ratingScale,
    message: f.message || undefined,
    email: f.email,
    url: f.url ?? (typeof location === "undefined" ? undefined : cleanUrl(location.href)),
    links: {
      crash_id: l.crashId,
      event_id: l.eventId,
      ai: {
        conversation_id: l.conversationId,
        message_id: l.messageId,
        ai_request_id: l.aiRequestId,
      },
    },
    screenshot_attachment: screenshot,
    metadata: f.metadata,
    source: f.source,
    client: o.client,
    release: o.release ?? o.appVersion,
    ...(granted
      ? {
          session_id: st.sessionId,
          user: { anonymous_id: st.anonymousId, app_user_id: st.appUserId ?? undefined },
        }
      : {}),
  };
}

export async function send(api: KetPluginApi, f: FeedbackInput): Promise<FeedbackResult> {
  // a survey response carries its answers in metadata; its text comes from an open-text answer
  if (typeof f?.message !== "string" || (!f.message.trim() && f.source !== "survey"))
    throw new FeedbackError("a message is required", 400, "invalid_input");
  const st = api.state();
  const shot = f.screenshot;
  const name = shot ? `screenshot.${EXT[shot.type] ?? "png"}` : undefined;
  const payload = JSON.stringify(item(api, f, name));
  const token = st.consent === "granted" && st.appUserId ? st.userToken : undefined;
  const head = {
    sent_at: new Date(api.now()).toISOString(),
    sdk: { name: "ket.js", version: LIB_VERSION },
    consent: st.consentBits,
    user_token: token,
  };
  const parts: BlobPart[] = [
    `${JSON.stringify(head)}\n`,
    `${JSON.stringify({ type: "ket.feedback", length: byteLen(payload), content_type: "application/json" })}\n`,
    `${payload}\n`,
  ];
  if (shot && name)
    parts.push(
      `${JSON.stringify({ type: "attachment", length: shot.size, filename: name, content_type: shot.type || "image/png" })}\n`,
      shot,
      "\n",
    );
  let res: Response;
  try {
    res = await fetch(`${st.host}/i/v1/envelope`, {
      method: "POST",
      headers: { authorization: `Bearer ${st.key}`, "content-type": "application/x-ket-envelope" },
      body: new Blob(parts),
      signal: timeoutSignal(60_000),
    });
  } catch (e) {
    api.log("feedback send failed", e);
    throw new FeedbackError("feedback could not be sent", 0);
  }
  const body = await res.json().catch(() => ({}));
  if (!res.ok)
    throw new FeedbackError(
      body.title ?? `feedback refused (${res.status})`,
      res.status,
      body.code,
      Number(res.headers.get("retry-after")) || undefined,
    );
  const fb = body.feedback?.[0];
  if (!fb) throw new FeedbackError("feedback refused", 400, "feedback_rejected");
  return { id: fb.id ?? null, duplicate: !!fb.duplicate };
}

const list = <T>(v: unknown, d: T[]): T[] => (Array.isArray(v) && v.length ? (v as T[]) : d);

/** The env's widget config; throws when it cannot be read (the widget then uses the built-in set). */
export async function config(api: KetPluginApi): Promise<FeedbackConfig> {
  const st = api.state();
  const res = await fetch(`${st.host}/i/v1/feedback/config`, {
    headers: { authorization: `Bearer ${st.key}` },
    signal: timeoutSignal(10_000),
  });
  if (!res.ok) throw new FeedbackError(`feedback config: HTTP ${res.status}`, res.status);
  const j = await res.json();
  return {
    version: String(j.version ?? ""),
    kinds: list<string>(j.kinds, DEFAULT_CONFIG.kinds),
    sentimentOptions: list(j.sentiment_options, DEFAULT_CONFIG.sentimentOptions),
    emailField: j.email_field !== false,
    screenshots: j.screenshots !== false,
    consentText: typeof j.consent_text === "string" && j.consent_text ? j.consent_text : null,
    look: j.look && typeof j.look === "object" ? j.look : null,
  };
}
