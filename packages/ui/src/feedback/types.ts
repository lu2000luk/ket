/** One configured sentiment choice (06 §3.6): `value` is what is sent, `score` 0 (worst) .. 1 (best). */
export interface SentimentOption {
  value: string;
  label: string;
  /** An emoji or a built-in icon name (`thumbs-up`, `thumbs-down`, `smile`, `meh`, `frown`, `heart`, `star`). */
  icon?: string;
  score: number;
}

import type { Look } from "../look.ts";

/** What `GET /i/v1/feedback/config` returns, in JS casing (06 §3.6 SDK delivery). */
export interface FeedbackConfig {
  /** The config hash (the endpoint's ETag); "" for the built-in fallback. */
  version: string;
  kinds: string[];
  sentimentOptions: SentimentOption[];
  emailField: boolean;
  screenshots: boolean;
  /** A consent text the user must tick before sending, or null. */
  consentText: string | null;
  /** The env's widget look from the dashboard's widget studio (options in code win), or none. */
  look?: Look | null;
}

/** Links of one feedback item (06 §3.2): a crash (`crs_…` or its event uuid), an event, an AI message. */
export interface FeedbackLinks {
  crashId?: string;
  eventId?: string;
  conversationId?: string;
  messageId?: string;
  aiRequestId?: string;
}

/** `ket.feedback.send` input (06 §3.1). */
export interface FeedbackInput {
  /** ≤ 10,000 characters. */
  message: string;
  /** One of the configured kinds; the server picks `other` when omitted. */
  kind?: string;
  /** A configured sentiment option `value`. */
  sentiment?: string;
  /** A numeric survey answer, 0..ratingScale (default scale 5). */
  rating?: number;
  ratingScale?: number;
  email?: string;
  /** PNG, JPEG or WebP, ≤ 2 MiB from the widget (the server takes ≤ 5 MiB). */
  screenshot?: Blob;
  links?: FeedbackLinks;
  /** ≤ 4 KiB as JSON. */
  metadata?: Record<string, unknown>;
  /** A feedback-source registry key (`widget`, `api`, `crash_dialog`, …); default `api`. */
  source?: string;
  /** The page; default the current URL. */
  url?: string;
}

/** The stored feedback id (`fbk_…`); `duplicate` when a retry of an item already stored. */
export interface FeedbackResult {
  id: string | null;
  duplicate: boolean;
}

/** What the widget needs from a client: `ket.feedback` of `@ket/js` is one. */
export interface FeedbackClient {
  config(): Promise<FeedbackConfig>;
  send(input: FeedbackInput): Promise<FeedbackResult>;
}

/** Thrown by `send` for a refused or failed submission. */
export class FeedbackError extends Error {
  /** The HTTP status, 0 for a network failure. */
  readonly status: number;
  /** The Ket error code (`rate_limited`, `invalid_input`, …). */
  readonly code?: string;
  /** Seconds, from `Retry-After`. */
  readonly retryAfter?: number;
  constructor(message: string, status: number, code?: string, retryAfter?: number) {
    super(message);
    this.name = "FeedbackError";
    this.status = status;
    this.code = code;
    this.retryAfter = retryAfter;
  }
}

/** The built-in option set (06 §3.6; the same as `@ket/js/ai`), used when no configured one is known. */
export const DEFAULT_SENTIMENT_OPTIONS: readonly SentimentOption[] = [
  { value: "negative", label: "Negative", icon: "thumbs-down", score: 0 },
  { value: "neutral", label: "Neutral", score: 0.5 },
  { value: "positive", label: "Positive", icon: "thumbs-up", score: 1 },
];

/** What the widget falls back to when the config fetch fails (06 §3.6). */
export const DEFAULT_CONFIG: FeedbackConfig = {
  version: "",
  kinds: ["bug", "idea", "praise", "question", "other"],
  sentimentOptions: DEFAULT_SENTIMENT_OPTIONS.slice(),
  emailField: true,
  screenshots: true,
  consentText: null,
};
