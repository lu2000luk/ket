// Behavior policy shapes as the policies Ops return them (05 §8.6) and the helpers the policy screens share.
import type { Readout, ResultBody } from "./experiments";

export type PolicyStatus = "draft" | "learning" | "active" | "paused" | "halted";
export const POLICY_STATUSES: PolicyStatus[] = ["draft", "learning", "active", "paused", "halted"];

export const POLICY_TONE = {
  draft: "neutral",
  learning: "info",
  active: "success",
  paused: "warning",
  halted: "error",
} as const;

export const PRESETS = ["conservative", "balanced", "aggressive"] as const;
export type Preset = (typeof PRESETS)[number];

export interface Candidate {
  flag: string;
  variants: string[];
  control?: string;
  cost?: Record<string, number>;
}

export interface Target {
  key: string;
  weight: number;
  kind: "conditioned" | "cohort" | "manual" | "script";
  event?: string;
  cohort?: string;
  lookback_days?: number;
}

export interface PolicyDefinition {
  space: string;
  candidates: Candidate[];
  targets: Target[];
  distance?: string;
  delta_source: "randomized" | "observational";
  explore_bp: number;
  holdout_bp: number;
  min_margin_z?: number;
  min_dwell_days?: number;
  max_model_age_days?: number;
  refit?: "daily" | "manual";
  caps?: Record<string, number>;
  exclude?: string | null;
  [k: string]: unknown;
}

export interface Policy {
  id: string;
  key: string;
  name: string;
  status: PolicyStatus;
  definition: PolicyDefinition;
  preset: Preset | null;
  experiment_id: string | null;
  current_model: number | null;
  fitted_at: string | null;
  assigned_model: number | null;
  assigned_at: string | null;
  halt_reason: { reason: string; note?: string; at?: string } | null;
  created_at: string;
  updated_at: string;
}

export interface PolicyModel {
  id: string;
  version: number;
  delta_source: "randomized" | "observational";
  biased: boolean;
  badge: string | null;
  state: "ready" | "learning" | "blocked";
  current: boolean;
  fitted_at: string;
  deltas?: Record<string, Record<string, { n: number; exploitable: boolean; delta: number[] }>>;
}

export interface PolicyResults {
  status: PolicyStatus;
  halt_reason: Policy["halt_reason"];
  experiment_id: string | null;
  started_at: string | null;
  control: string | null;
  arms: { arm: string; share: number }[];
  biased: boolean;
  badge: string | null;
  readout: Readout | null;
  result: { computed_at: string; window_end: string; result: ResultBody } | null;
}

/** "10% explore · 5% holdout" from basis points. */
export const sharesLabel = (d: Pick<PolicyDefinition, "explore_bp" | "holdout_bp">) =>
  `${d.explore_bp / 100}% explore · ${d.holdout_bp / 100}% holdout`;

/** The largest absolute delta of a model, the heatmap's color scale (at least 0.01). */
export function deltaScale(deltas: NonNullable<PolicyModel["deltas"]>): number {
  const all = Object.values(deltas).flatMap((vs) =>
    Object.values(vs).flatMap((v) => v.delta.map(Math.abs)),
  );
  return Math.max(0.01, ...all.filter(Number.isFinite));
}
