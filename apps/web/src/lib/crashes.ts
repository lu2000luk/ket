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
  "cloudflare-worker",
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
  /** `iss_` id once grouped (#87) */
  issue_id?: string | null;
  priority?: number;
  /** the OpenTelemetry trace the SDK sent (`contexts.trace.trace_id`) */
  trace_id?: string | null;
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
  /** set by the symbolizer (06 §2.5): the original minified/native values are in `raw` */
  symbolicated?: boolean;
  inlined?: boolean;
  raw?: Pick<
    Frame,
    "abs_path" | "filename" | "function" | "lineno" | "colno" | "instruction_addr"
  > | null;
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
  /** in object storage (#89): downloadable through `attachments.get` */
  stored?: boolean;
  key?: string;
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
  /** the SDK's active flags at crash time (#89) */
  flags?: Record<string, string> | null;
  issue_id?: string | null;
  platform?: string | null;
  release?: string | null;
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

// --- issues, releases, artifacts, alert rules (06 §2.7, §2.10, §2.13; the crash dashboard, #103) ---------------

export const STATUSES = ["unresolved", "resolved", "ignored"] as const;
export const SUBSTATUSES = ["new", "ongoing", "regressed", "escalating"] as const;
export const SORTS = ["last_seen", "first_seen", "times_seen", "priority"] as const;
export const PRIORITIES = [5, 4, 3, 2, 1] as const;

export interface Issue {
  id: string;
  short_id: string;
  env_id: string;
  title: string;
  culprit: string | null;
  platform: string;
  level: string;
  status: (typeof STATUSES)[number];
  substatus: (typeof SUBSTATUSES)[number];
  resolution: { mode?: string; release?: string } | null;
  ignore_condition: {
    mode?: string;
    count?: number;
    until?: string;
    window_s?: number;
  } | null;
  priority: number;
  priority_auto: number;
  priority_override: number | null;
  assignee_id: string | null;
  first_seen_at: string;
  last_seen_at: string;
  times_seen: number;
  first_release: string | null;
  last_release: string | null;
  resolved_at: string | null;
  regressed_at: string | null;
  merged_into_id: string | null;
  links: { url: string; provider?: string; title?: string; added_at?: string }[];
  fingerprint: string;
  grouping_version: number;
  overflow: boolean;
}

export interface IssueStats {
  occurrences: number;
  users: number;
  occurrences_24h: number;
  users_24h: number;
  latest_id: string | null;
  hourly: { hour: string; occurrences: number }[];
}

export interface IssueDetail extends Issue {
  merged_ids: string[];
  stats: IssueStats | null;
  /** commits of its release that touched the files in its stack */
  suspect_commits?: {
    release?: string;
    commits?: {
      sha?: string;
      message?: string | null;
      author_name?: string | null;
      authored_at?: string | null;
      url?: string | null;
      files?: string[];
    }[];
  } | null;
}

export interface IssuePage {
  issues: Issue[];
  next: string | null;
}

export interface Activity {
  id: string;
  issue_id: string;
  kind: string;
  actor_kind: string;
  actor_id: string | null;
  data: Record<string, unknown>;
  inserted_at: string;
}

export interface Trends {
  period: "24h" | "14d";
  buckets: string[];
  issues: { id: string; counts: number[] }[];
}

export interface TagDistribution {
  days: number;
  total: number;
  tags: { key: string; values: { value: string; count: number }[] }[];
}

export interface Deploy {
  id: string;
  release_id: string;
  version: string | null;
  env_id: string;
  deployed_at: string;
  url: string | null;
}

export interface Release {
  id: string;
  project_id: string;
  version: string;
  semver: boolean;
  first_seen_at: string;
  deploys: Deploy[];
  /** `forge`: imported by the project's release source, with what the forge says of it */
  source?: string;
  external_url?: string | null;
  notes?: string | null;
  prerelease?: boolean;
  commit_sha?: string | null;
}

export interface ReleaseHealthRow {
  release: string;
  sessions: number;
  errored_sessions: number;
  abnormal_sessions: number;
  crashed_sessions: number;
  users: number;
  crashed_users: number;
  crash_free_sessions: number | null;
  crash_free_users: number | null;
  adoption: number;
}

export interface ReleaseHealth {
  from: string;
  to: string;
  approximate: boolean;
  releases: ReleaseHealthRow[];
}

export const UPLOAD_STATUSES = ["pending", "queued", "processing", "done", "failed"] as const;
// Ket.Crashes.Artifacts.types/0
export const ARTIFACT_TYPES = [
  "bundle",
  "sourcemap",
  "proguard",
  "dsym",
  "macho",
  "elf",
  "pe",
  "pdb",
  "breakpad",
  "wasm",
] as const;

export interface Upload {
  id: string;
  project_id: string;
  type: string;
  name: string | null;
  release: string | null;
  dist: string | null;
  status: (typeof UPLOAD_STATUSES)[number];
  error: string | null;
  size_bytes: number | null;
  max_bytes: number;
  artifact_count: number;
  created_by: string | null;
  inserted_at: string;
  updated_at: string;
}

export interface Artifact {
  id: string;
  project_id: string;
  upload_id: string;
  kind: string;
  debug_id: string | null;
  code_id: string | null;
  arch: string | null;
  release: string | null;
  dist: string | null;
  path: string | null;
  code_file: string | null;
  size_bytes: number;
  features: string[];
  cache_format: number | null;
  last_used_at: string | null;
  inserted_at: string;
}

export interface SymbolizerNode {
  node: string;
  running?: boolean;
  ready?: boolean;
  version?: string | null;
  restarts?: number;
  threads?: number;
  memory_max?: number;
  error?: string | null;
}

export type Json = Record<string, unknown>;

export interface AlertRule {
  id: string;
  env_id: string;
  name: string;
  match: "any" | "all";
  conditions: Json[];
  filters: Json[];
  actions: Json[];
  action_interval_s: number;
  digest: "hour" | "day" | "week" | null;
  digest_sent_at: string | null;
  enabled: boolean;
  created_by: string | null;
  inserted_at: string;
  updated_at: string;
}

export const CONDITION_TYPES = [
  "new_issue",
  "regression",
  "issue_escalating",
  "frequency",
  "users",
  "priority_at_least",
] as const;
export const FILTER_TYPES = ["level", "client", "release", "tag", "handled"] as const;
export const ACTION_TYPES = [
  "discord",
  "slack",
  "email",
  "webhook",
  "pagerduty",
  "msteams",
  "script",
  "integration",
] as const;

export interface ReportFilter {
  min_level: string | null;
  new_or_regressed_only: boolean;
  clients: string[] | null;
  max_per_issue_per_minute: number;
}

export interface CrashContextData {
  id: string;
  ts: string;
  breadcrumbs: Breadcrumb[];
  events_before: { uuid: string; event: string; ts: string; pathname: string }[];
  flags: {
    key: string;
    variant: string | null;
    source: "sdk" | "exposure" | "sdk+exposure";
    exposed_variant: string | null;
    exposed_at: string | null;
    flag_id: string | null;
    name: string | null;
    version: number | null;
    current_version: number | null;
  }[];
  ai: {
    conversation_id: string | null;
    message_id: string | null;
    preceding_request: { id: string; conversation_id: string | null; ts: string } | null;
  };
}

/** The effective priority (the override wins). */
export const effectivePriority = (i: Pick<Issue, "priority" | "priority_override">) =>
  i.priority_override ?? i.priority;

/** 5 = most urgent (OD-06). */
export function priorityVariant(p: number): BadgeProps["variant"] {
  if (p >= 5) return "destructive";
  if (p === 4) return "error";
  if (p === 3) return "warning";
  if (p === 2) return "info";
  return "secondary";
}

export function statusVariant(s: string): BadgeProps["variant"] {
  if (s === "resolved") return "success";
  if (s === "ignored") return "secondary";
  return "outline";
}

export function substatusVariant(s: string): BadgeProps["variant"] {
  if (s === "regressed" || s === "escalating") return "error";
  if (s === "new") return "info";
  return "secondary";
}

/** A 0..1 rate as "99.2 %", or "—" without data. */
export function formatRate(r: number | null | undefined): string {
  if (r == null || Number.isNaN(r)) return "—";
  const pct = r * 100;
  // 99.95 % must not round up to a perfect 100 %
  const shown = pct >= 99.995 && pct < 100 ? 99.99 : Number(pct.toFixed(pct >= 99 ? 2 : 1));
  return `${shown} %`;
}

/** Bytes of an upload, or "—" when not known yet. */
export const formatSize = (n: number | null | undefined) => (n == null ? "—" : formatBytes(n));
