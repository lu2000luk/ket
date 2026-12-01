// Flag shapes as the flags Ops return them (05 §2.1, §4.4) and the pure helpers the flag screens share.
import type { IconSpec } from "@/components/icons/entity-icon";
export type ValueType = "boolean" | "string" | "number" | "integer" | "enum" | "json";
export const VALUE_TYPES: ValueType[] = ["boolean", "string", "number", "integer", "enum", "json"];

export interface Variant {
  key: string;
  value: unknown;
  name?: string;
  description?: string;
}

/** `default_serve` / a rule's serve part: one variant, or a rollout with a split (weights sum to 100000). */
export interface Serve {
  variant?: string;
  rollout?: number;
  split?: [string, number][];
}

export interface Rule {
  id?: string;
  name?: string;
  description?: string;
  expr?: string;
  serve?: string;
  rollout?: number;
  split?: [string, number][];
  salt?: string;
  // compiled by the server; dropped and recompiled on save
  kir?: unknown;
  locality?: "local" | "server";
  regex?: unknown;
  cohorts?: string[];
}

export type TargetList = string[] | { set: string; count?: number };
export interface Prerequisite {
  flag: string;
  variants: string[];
}

export interface FlagDefinition {
  id: string;
  project_id: string;
  key: string;
  name: string;
  description: string | null;
  /** owner item 3n */
  icon?: IconSpec | null;
  value_type: ValueType;
  variants: Variant[];
  value_schema: Record<string, unknown> | null;
  enum_values: string[] | null;
  lifecycle: "temporary" | "permanent";
  owner_member_id: string | null;
  tags: string[];
  expires_on: string | null;
  client_visible: boolean;
  archived_at: string | null;
  updated_at?: string;
}

export interface EnvState {
  off_variant: string;
  default_serve: Serve;
  rules: Rule[];
  targets: Record<string, TargetList>;
  prerequisites: Prerequisite[];
  bucket_by: string;
  track_exposures: boolean;
  hook_enabled: boolean;
  allow_user_overrides: boolean;
  allow_script_control: boolean;
}

export interface EnvFlag extends FlagDefinition, EnvState {
  env_id: string;
  version: number;
  enabled: boolean;
  locality: "local" | "server";
  updated_by: string | null;
}

export const STATE_FIELDS = [
  "off_variant",
  "default_serve",
  "rules",
  "targets",
  "prerequisites",
  "bucket_by",
  "track_exposures",
  "hook_enabled",
  "allow_user_overrides",
  "allow_script_control",
] as const satisfies readonly (keyof EnvState)[];

/** 100000 = 100 % (05 §4.1: percentages are integers in 0..100000). */
export const FULL = 100_000;
export const toPercent = (units: number) => units / 1000;
export const toUnits = (percent: number) => Math.round(percent * 1000);
export const formatPercent = (units: number) => `${toPercent(units)}%`;

/** Weights that sum to 100000, spread as evenly as integers allow (the remainder goes to the first). */
export function evenSplit(keys: string[]): [string, number][] {
  if (keys.length === 0) return [];
  const w = Math.floor(FULL / keys.length);
  return keys.map((k, i) => [k, i === 0 ? FULL - w * (keys.length - 1) : w]);
}

export const splitTotal = (split: [string, number][] = []) => split.reduce((a, [, w]) => a + w, 0);

// the compiled fields the server adds to a rule; recompiled from `expr`
const DERIVED = ["kir", "locality", "regex", "cohorts"] as const;

export function stripRule(r: Rule): Rule {
  const out: Rule = { ...r };
  for (const k of DERIVED) delete out[k];
  return out;
}

export function editableState(f: EnvState): EnvState {
  return {
    off_variant: f.off_variant,
    default_serve: f.default_serve,
    rules: f.rules.map(stripRule),
    targets: f.targets,
    prerequisites: f.prerequisites,
    bucket_by: f.bucket_by,
    track_exposures: f.track_exposures,
    hook_enabled: f.hook_enabled,
    allow_user_overrides: f.allow_user_overrides,
    allow_script_control: f.allow_script_control,
  };
}

const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);

// an empty condition matches everyone, as the server's default `true`
const normRule = (r: Rule): Rule => (r.expr?.trim() ? r : { ...r, expr: "true" });

/** The `flags.update` patch: the state fields of `draft` that differ from `base`. */
export function statePatch(base: EnvState, draft: EnvState): Partial<EnvState> {
  const b = editableState(base);
  const d = { ...draft, rules: draft.rules.map(normRule) };
  const out: Partial<EnvState> = {};
  for (const k of STATE_FIELDS) if (!same(b[k], d[k])) (out as Record<string, unknown>)[k] = d[k];
  return out;
}

/** A rule's serve part as a `Serve` (rules name their variant `serve`). */
export const ruleServe = (r: Rule): Serve =>
  r.serve !== undefined ? { variant: r.serve } : { rollout: r.rollout, split: r.split };

export function withServe(r: Rule, s: Serve): Rule {
  const { serve: _s, rollout: _r, split: _p, ...rest } = r;
  if (s.variant !== undefined) return { ...rest, serve: s.variant };
  return { ...rest, ...(s.rollout !== undefined ? { rollout: s.rollout } : {}), split: s.split };
}

/** A short text for a serve: `on`, or `25% → on 50% / off 50%`. */
export function describeServe(s: Serve | undefined): string {
  if (!s) return "";
  if (s.variant !== undefined) return s.variant;
  const parts = (s.split ?? []).map(([k, w]) => `${k} ${formatPercent(w)}`).join(" / ");
  return `${formatPercent(s.rollout ?? FULL)} → ${parts}`;
}

export const FLAG_KEY = /^[a-z0-9][a-z0-9_.-]{0,99}$/;
export const NAME = /^[A-Za-z0-9_.-]{1,64}$/;

/** Starting variants for a new flag of `type` (booleans get off/on from the server). */
export function defaultVariants(type: ValueType, members: string[] = []): Variant[] | undefined {
  switch (type) {
    case "boolean":
      return undefined;
    case "string":
      return [
        { key: "control", value: "control" },
        { key: "treatment", value: "treatment" },
      ];
    case "number":
    case "integer":
      return [
        { key: "low", value: 0 },
        { key: "high", value: 1 },
      ];
    case "enum":
      return members.map((m) => ({ key: m, value: m }));
    case "json":
      return [{ key: "default", value: {} }];
  }
}

/** Whether `v` is a valid value of `type` (05 R-14; the server checks again). */
export function validValue(type: ValueType, v: unknown, members: string[] | null = null) {
  switch (type) {
    case "boolean":
      return typeof v === "boolean";
    case "string":
      return typeof v === "string";
    case "number":
      return typeof v === "number" && Number.isFinite(v);
    case "integer":
      return typeof v === "number" && Number.isSafeInteger(v);
    case "enum":
      return typeof v === "string" && (members ?? []).includes(v);
    case "json":
      return v !== undefined;
  }
}

/** How app code reads the flag (`@ket/js` and `@ket/react`). */
export function sdkSnippet(f: Pick<FlagDefinition, "key" | "value_type" | "variants">) {
  const k = JSON.stringify(f.key);
  const off = f.variants[0]?.value;
  const def = JSON.stringify(off ?? null);
  switch (f.value_type) {
    case "boolean":
      return { js: `ket.flags.isEnabled(${k})`, react: `const on = useFlag(${k});` };
    case "integer":
      return {
        js: `ket.flags.getInt(${k}, ${def})`,
        react: `const n = useFlagInt(${k}, ${def});`,
      };
    case "enum":
      return {
        js: `ket.flags.getEnum(${k}, ${def})`,
        react: `const v = useFlagEnum(${k}, ${def});`,
      };
    case "json":
      return {
        js: `ket.flags.getConfig(${k}, ${def})`,
        react: `const config = useConfig(${k}, ${def});`,
      };
    default:
      return {
        js: `ket.flags.getValue(${k}, ${def})`,
        react: `const v = useFlag(${k}, ${def});`,
      };
  }
}

/** Ids typed one per line (or comma separated), trimmed, empty and repeated ones dropped. */
export function parseIds(text: string): string[] {
  return [
    ...new Set(
      text
        .split(/[\n,]/)
        .map((s) => s.trim())
        .filter(Boolean),
    ),
  ];
}
