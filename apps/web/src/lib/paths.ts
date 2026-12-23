// URL scheme `/:org/:project/:env/<area>/…` (08 §2.5): reserved slugs, last-env memory and the env switch rule.
import type { MeEnv, MeOrg, MeProject } from "./session";

// first segments that are never an org (mirrors Ket.Tenancy reserved slugs; dots/underscores cannot be slugs anyway)
export const RESERVED = new Set(
  "login signup logout forgot reset invite verify sso oauth device setup account admin api i f c ai mcp socket assets s docs ofrep".split(
    " ",
  ),
);

/** Areas whose sub-path survives an env switch: the resource is project-level (08 §2.5 level P / P+E). */
const PROJECT_LEVEL = [
  "flags",
  "scripts",
  "configs",
  "computed",
  "behavior",
  "properties",
  "debug-artifacts",
  "releases",
  "settings",
  "events/definitions",
  "ai/models",
  "ai/prompts",
  "messaging/templates",
  "offers",
  "compliance/legal",
];
// env-level pages under a project-level area (08 §2.5 level E): keep the page, drop the resource id
const ENV_LEVEL = ["settings/keys"];
// areas two segments deep (`/events/live`, `/ai/requests`)
const NESTED = new Set(["events", "ai", "messaging", "compliance"]);

/**
 * The path after switching `pathname` (inside `/:org/:project/:env`) to env `to`: project-level resources keep the
 * sub-path, everything else goes to its area index, the env home stays the env home.
 */
export function switchEnvPath(pathname: string, to: string): string {
  const [, org, project, , ...rest] = pathname.split("/");
  const base = `/${org}/${project}/${to}`;
  const sub = rest.filter(Boolean);
  if (sub.length === 0) return base;
  const joined = sub.join("/");
  const envLevel = ENV_LEVEL.find((a) => joined === a || joined.startsWith(`${a}/`));
  if (envLevel) return `${base}/${envLevel}`;
  if (PROJECT_LEVEL.some((a) => joined === a || joined.startsWith(`${a}/`)))
    return `${base}/${joined}`;
  const area = NESTED.has(sub[0]) && sub[1] ? sub.slice(0, 2) : sub.slice(0, 1);
  return `${base}/${area.join("/")}`;
}

type LastEnv = { org: string; project: string; env: string; byProject?: Record<string, string> };

function readLast(): LastEnv | null {
  try {
    return JSON.parse(localStorage.getItem("ket:last-env") ?? "null");
  } catch {
    return null;
  }
}

/** Remembers the env last opened, overall and per project (`ket:last-env`, 08 §2.8). */
export function rememberEnv(org: string, project: string, env: string) {
  const last = readLast();
  const byProject = { ...(last?.byProject ?? {}), [`${org}/${project}`]: env };
  try {
    localStorage.setItem("ket:last-env", JSON.stringify({ org, project, env, byProject }));
  } catch {
    // storage blocked: nothing to remember
  }
}

/** The env to open for a project: the one last used there, else production, else the first. */
export function defaultEnv(org: MeOrg, project: MeProject): MeEnv | undefined {
  const slug = readLast()?.byProject?.[`${org.slug}/${project.slug}`];
  const envs = project.environments;
  return envs.find((e) => e.slug === slug) ?? envs.find((e) => e.kind === "production") ?? envs[0];
}

/** Where `/` goes: the last env if it is still visible, else the first env of the first project. */
export function homePath(orgs: MeOrg[]): string | null {
  const last = readLast();
  if (last) {
    const o = orgs.find((x) => x.slug === last.org);
    const p = o?.projects.find((x) => x.slug === last.project);
    if (o && p?.environments.some((e) => e.slug === last.env))
      return `/${o.slug}/${p.slug}/${last.env}`;
  }
  for (const o of orgs) {
    for (const p of o.projects) {
      const e = defaultEnv(o, p);
      if (e) return `/${o.slug}/${p.slug}/${e.slug}`;
    }
    return `/${o.slug}`;
  }
  return null;
}

/** A `?next=` value that stays on this origin (open-redirect guard). */
export function safeNext(next: unknown): string {
  return typeof next === "string" && /^\/(?![/\\])/.test(next) ? next : "/";
}
