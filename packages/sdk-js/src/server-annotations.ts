// Chart annotations from a server key (22 §20): `annotations.create` / `annotations.list` on the project the key
// belongs to (`/api/v1/projects/current/...`).
import { timeoutSignal } from "./util.ts";

/** An annotation as the API returns it. */
export interface Annotation {
  id: string;
  text: string;
  starts_at: string;
  ends_at: string | null;
  kind: string;
  source: string;
  scope: "project" | "dashboard" | "insight";
  scope_id: string | null;
  env_id: string | null;
  tags: string[];
  color: string;
  url: string | null;
  hidden: boolean;
  visible: boolean;
}

type Time = Date | string | number;

export interface AnnotationInput {
  text: string;
  /** The moment, or the start of a range; default now. */
  at?: Time;
  /** The end of a range. */
  endAt?: Time;
  /** An env id or slug; default the key's env, null every env. */
  env?: string | null;
  scope?: "project" | "dashboard" | "insight";
  /** `dsh_` or `ins_` id, with scope dashboard / insight. */
  scopeId?: string;
  tags?: string[];
  url?: string;
  color?: string;
}

export interface AnnotationQuery {
  from?: Time;
  to?: Time;
  env?: string;
  kinds?: string[];
  tags?: string[];
  scope?: "project" | "dashboard" | "insight";
  scopeId?: string;
  q?: string;
}

export interface KetAnnotations {
  /** Adds an annotation (the key needs insights:write); resolves with the stored row. */
  create(a: AnnotationInput): Promise<Annotation>;
  /** Visible annotations overlapping from..to, newest first (one page; the key needs insights:read). */
  list(q?: AnnotationQuery): Promise<Annotation[]>;
}

const iso = (t: Time | undefined) => (t === undefined ? undefined : new Date(t).toISOString());

export function annotationsClient(host: string, key: string, timeoutMs: number): KetAnnotations {
  const base = `${host}/api/v1/projects/current/annotations`;
  const call = async <T>(url: string, init: RequestInit = {}): Promise<T> => {
    const res = await fetch(url, {
      ...init,
      headers: {
        authorization: `Bearer ${key}`,
        ...(init.body ? { "content-type": "application/json" } : {}),
      },
      signal: timeoutSignal(timeoutMs),
    });
    const body = (await res.json().catch(() => null)) as T & { detail?: string; title?: string };
    if (!res.ok)
      throw new Error(`ket annotations: ${res.status} ${body?.detail ?? body?.title ?? ""}`.trim());
    return body;
  };

  return {
    create: (a) =>
      call<Annotation>(base, {
        method: "POST",
        body: JSON.stringify({
          text: a.text,
          starts_at: iso(a.at),
          ends_at: iso(a.endAt),
          ...(a.env === undefined ? {} : { env_id: a.env }),
          scope: a.scope,
          scope_id: a.scopeId,
          tags: a.tags,
          url: a.url,
          color: a.color,
        }),
      }),
    async list(q = {}) {
      const p = new URLSearchParams();
      const put = (k: string, v: string | undefined) => v !== undefined && p.append(k, v);
      put("from", iso(q.from));
      put("to", iso(q.to));
      put("env_id", q.env);
      put("scope", q.scope);
      put("scope_id", q.scopeId);
      put("q", q.q);
      // arrays go as JSON text (a tag may hold a comma)
      if (q.kinds?.length) p.set("kinds", JSON.stringify(q.kinds));
      if (q.tags?.length) p.set("tags", JSON.stringify(q.tags));
      const qs = p.toString();
      return (await call<{ annotations: Annotation[] }>(qs ? `${base}?${qs}` : base)).annotations;
    },
  };
}
