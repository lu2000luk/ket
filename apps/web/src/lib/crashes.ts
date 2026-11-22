// Crash occurrence shapes of `crashes.list` / `crashes.get` (06 §2.2.2 normalized event, §2.3 raw reads) and the
// small helpers the crash pages share.
import type { BadgeProps } from "@/components/ui/badge";
import { locale, t } from "./i18n";

export const LEVELS = ["debug", "info", "warning", "error", "fatal"] as const;
export type Level = (typeof LEVELS)[number];
// Ket.Crashes.Normalize @platforms
export const PLATFORMS = [
  "javascript",
  "node",
  "python",
  "go",
  "cocoa",
  "java",
  "native",
  "elixir",
  "other",
] as const;

export interface Occurrence {
  id: string;
  ts: string;
  received_at: string;
  release: string;
  platform: string;
  level: string;
  handled: boolean;
  exception_type: string;
  message: string;
  os: string;
  os_version: string;
  device_model: string;
  app_version: string;
  /** null without pii:read */
  distinct_id: string | null;
  user_id: string;
  session_id: string;
  identity_verified: boolean;
}

export interface Frame {
  abs_path?: string;
  filename?: string;
  function?: string;
  module?: string;
  package?: string;
  raw_function?: string;
  symbol?: string;
  platform?: string;
  debug_id?: string;
  instruction_addr?: string;
  symbol_addr?: string;
  image_addr?: string;
  addr_mode?: string;
  context_line?: string;
  pre_context?: string[];
  post_context?: string[];
  lineno?: number;
  colno?: number;
  in_app?: boolean;
}
export interface Stacktrace {
  frames: Frame[];
}
export interface ExceptionValue {
  type?: string | null;
  value?: string | null;
  module?: string | null;
  thread_id?: string | null;
  mechanism?: { type?: string | null; handled?: boolean | null; synthetic?: boolean | null } | null;
  stacktrace?: Stacktrace | null;
}
export interface Thread {
  id?: string | null;
  name?: string | null;
  crashed?: boolean | null;
  current?: boolean | null;
  stacktrace?: Stacktrace | null;
}
export interface Breadcrumb {
  ts?: number | null;
  type?: string | null;
  category?: string | null;
  level?: string | null;
  message?: string | null;
  data?: unknown;
}
export interface Attachment {
  id: string;
  name: string;
  content_type: string;
  attachment_type: string;
  size: number;
}

/** The normalized event in `crashes.get`'s `payload`; every field may be missing on hostile or old input. */
export interface CrashPayload {
  event_id?: string;
  dist?: string | null;
  fingerprint?: string[] | null;
  exception?: ExceptionValue[] | null;
  message?: string | null;
  threads?: Thread[] | null;
  debug_meta?: { images?: Record<string, unknown>[] | null } | null;
  breadcrumbs?: Breadcrumb[] | null;
  contexts?: Record<string, Record<string, unknown> | null> | null;
  tags?: Record<string, string> | null;
  extra?: Record<string, unknown> | null;
  request?: {
    method?: string | null;
    url?: string | null;
    headers?: Record<string, string>;
  } | null;
  user?: { app_user_id?: string | null; anonymous_id?: string | null } | null;
  transaction?: string | null;
  session_id?: string | null;
  ai?: { conversation_id?: string | null; message_id?: string | null } | null;
  sdk?: { name?: string | null; version?: string | null } | null;
  attachments?: Attachment[] | null;
}

export interface OccurrenceDetail extends Occurrence {
  payload: CrashPayload;
}

export interface CrashPage {
  occurrences: Occurrence[];
  next: string | null;
}

export interface CrashSettings {
  env_id: string;
  attachment_max_bytes: number;
  minidump_max_bytes: number;
}

export interface SpoolNode {
  node: string;
  used_bytes?: number;
  max_bytes?: number;
  files?: number;
  oldest_file_at?: string | null;
  retention_s?: number;
  error?: string;
}

export const MIB = 1024 * 1024;
/** crash_settings.update bound (0..100 MiB) */
export const MAX_LIMIT_MIB = 100;

export function levelVariant(level: string): BadgeProps["variant"] {
  if (level === "fatal") return "destructive";
  if (level === "error") return "error";
  if (level === "warning") return "warning";
  if (level === "info") return "info";
  return "secondary";
}

const UNITS = ["B", "KiB", "MiB", "GiB", "TiB"];
export function formatBytes(n: number): string {
  let v = n;
  let u = 0;
  while (v >= 1024 && u < UNITS.length - 1) {
    v /= 1024;
    u++;
  }
  return `${u === 0 ? v : Number(v.toFixed(1))} ${UNITS[u]}`;
}

/** Exception chain outermost first (the payload is innermost-first, Sentry order). */
export function exceptionChain(p: CrashPayload): ExceptionValue[] {
  return [...(p.exception ?? [])].reverse();
}

/** Frames crashing frame first (the payload is oldest call first). */
export function framesNewestFirst(st: Stacktrace | null | undefined): Frame[] {
  return [...(st?.frames ?? [])].reverse();
}

/** `file:line:col` of a frame, or its instruction address for native frames. */
export function frameLocation(f: Frame): string {
  const file = f.filename || f.abs_path || f.module || f.package || "";
  const pos = f.lineno != null ? `:${f.lineno}${f.colno != null ? `:${f.colno}` : ""}` : "";
  return file ? file + pos : (f.instruction_addr ?? "");
}

export const frameFunction = (f: Frame) => f.function || f.raw_function || f.symbol || "?";

/** A crash's headline: the outermost exception, else the message. */
export function title(o: Pick<Occurrence, "exception_type" | "message">): string {
  if (o.exception_type && o.message) return `${o.exception_type}: ${o.message}`;
  return o.exception_type || o.message || t("crashes.no_message");
}

const clock = new Intl.DateTimeFormat(locale, {
  hour: "2-digit",
  minute: "2-digit",
  second: "2-digit",
  fractionalSecondDigits: 3,
  hour12: false,
});

/** Local `HH:MM:SS.mmm` and full ISO of a breadcrumb's epoch-ms time; null when missing or out of Date range (SDK input). */
export function crumbTime(ts: number | null | undefined): { text: string; iso: string } | null {
  if (ts == null) return null;
  const d = new Date(ts);
  if (Number.isNaN(d.getTime())) return null;
  return { text: clock.format(d), iso: d.toISOString() };
}
