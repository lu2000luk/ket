// Hook fixtures for the runner (30 §8.6): the ctx snapshot of a hook comes from `@ket/script-test`'s fixtures for its
// `ctx_schema` (`packages/cli/src/local/fixtures.ts`), with the variants a reader wants to try (an unverified or
// anonymous user, none), or from a preset: the owner examples' `packages/script-types/examples/tryit.json` and each
// recipe's `docs/recipes/<slug>/tryit.json` name their hook, the mocked world and fixtures with expectations.
import { forHook } from "../../../../packages/cli/src/local/fixtures.ts";
import type { Family, WorldSpec } from "./core.ts";

type Obj = Record<string, unknown>;

export interface Expect {
  /** partial match of the result */
  result?: unknown;
  /** each must be among the effects (partial match); [] = none */
  effects?: Obj[];
  /** event names triggered, in order; [] = none */
  triggered?: string[];
  /** each must be among the fetches (partial match); [] = none */
  fetches?: Obj[];
  /** bridge ops that must run; [] = none */
  ops?: string[];
  /** User Store values after the run, over all users; {} = no value */
  kv?: Obj;
}

export interface PresetFixture {
  name: string;
  /** overrides of the hook's fixture; `"$ago:2h"` is epoch ms 2 h ago, `"$ago-iso:3d"` the ISO time 3 days ago */
  ctx?: Obj;
  expect?: Expect;
}

export interface Preset {
  hook: string;
  world?: WorldSpec;
  fixtures: PresetFixture[];
}

/** A preset with its script, as the site ships it. */
export interface Example extends Preset {
  /** repo path of the script */
  file: string;
  code: string;
}

export interface Fixture {
  name: string;
  ctx: Obj;
  expect?: Expect;
}

const UNIT: Record<string, number> = { s: 1e3, m: 6e4, h: 36e5, d: 864e5 };

/** Replaces the relative-time tokens of a preset by values relative to `now`. */
export function resolveTokens(v: unknown, now = Date.now()): unknown {
  if (typeof v === "string") {
    const m = /^\$ago(-iso)?:(\d+)([smhd])$/.exec(v);
    if (!m) return v;
    const t = now - Number(m[2]) * UNIT[m[3]];
    return m[1] ? new Date(t).toISOString() : t;
  }
  if (Array.isArray(v)) return v.map((x) => resolveTokens(x, now));
  if (v && typeof v === "object")
    return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, resolveTokens(x, now)]));
  return v;
}

/** The fixtures to offer for `hook`: the preset's, else the default and its user variants. */
export function fixturesFor(hook: string, families: Family[], preset?: Preset): Fixture[] {
  const key = /:(.+)$/.exec(hook)?.[1];
  const make = (over: Obj = {}): Obj => {
    const ctx = forHook(hook, families, over);
    // a keyed event hook sees its own event
    if (key && ctx.event && typeof ctx.event === "object" && !(over.event as Obj | undefined)?.name)
      ctx.event = { ...(ctx.event as Obj), name: key };
    return ctx;
  };
  if (preset?.fixtures.length)
    return preset.fixtures.map((f) => ({
      name: f.name,
      ctx: make((resolveTokens(f.ctx ?? {}) as Obj) ?? {}),
      ...(f.expect ? { expect: f.expect } : {}),
    }));
  const base = make();
  const out: Fixture[] = [{ name: "Default", ctx: base }];
  if (base.user) {
    out.push(
      { name: "Unverified user", ctx: make({ user: { verified: false } }) },
      {
        name: "Anonymous user",
        ctx: make({ user: { appId: null, anonymousId: "anon-1", verified: false } }),
      },
      { name: "No user", ctx: { ...base, user: null } },
    );
  }
  return out;
}
