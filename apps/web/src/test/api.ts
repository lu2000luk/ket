// A mocked API client for page tests (owner ruling: Vitest + Testing Library against a mocked @ket/api client).
// Handlers answer Ops by name and session routes by "METHOD /path"; anything unhandled is a 404 ApiError, so a
// page calling something unexpected fails loudly. Every call is recorded in `calls`.
import {
  type Api,
  ApiError,
  type OpInput,
  type OpName,
  type SseOpts,
  type StreamEvent,
} from "@/lib/api";
import type { Me, MeEnv, MeOrg, MeProject } from "@/lib/session";

type Handler = (input: OpInput) => unknown;
/** An SSE route's events (by path below `/api/v1`); an async generator can wait on the test between events. */
export type StreamHandler = (opts: SseOpts) => Iterable<StreamEvent> | AsyncIterable<StreamEvent>;

/** One SSE event for a stream handler. */
export const ev = (event: string, data: unknown, id: string | null = null): StreamEvent => ({
  event,
  data,
  id,
});

export interface MockApi extends Api {
  calls: { kind: "op" | "request" | "sse"; name: string; input: unknown }[];
  csrf: string | null;
}

export function mockApi(
  handlers: {
    ops?: Partial<Record<OpName, Handler>>;
    requests?: Record<string, Handler>;
    streams?: Record<string, StreamHandler>;
  } = {},
): MockApi {
  const api: MockApi = {
    calls: [],
    csrf: null,
    async op<T>(name: OpName, input: OpInput = {}) {
      api.calls.push({ kind: "op", name, input });
      const h = handlers.ops?.[name];
      if (!h) throw new ApiError(404, "not_found", `unmocked op ${name}`);
      return (await h(input)) as T;
    },
    async request<T>(method: string, path: string, body?: unknown) {
      const name = `${method} ${path}`;
      api.calls.push({ kind: "request", name, input: body });
      const h = handlers.requests?.[name];
      if (!h) throw new ApiError(404, "not_found", `unmocked request ${name}`);
      return (await h((body ?? {}) as OpInput)) as T;
    },
    async *sse<T>(path: string, opts: SseOpts = {}) {
      api.calls.push({ kind: "sse", name: path, input: opts.lastEventId ?? null });
      const h = handlers.streams?.[path];
      if (!h) throw new ApiError(404, "not_found", `unmocked stream ${path}`);
      for await (const e of h(opts)) {
        if (opts.signal?.aborted) return;
        // like @ket/api: an `error` event ends the stream with its problem
        if (e.event === "error") {
          const d = (e.data ?? {}) as {
            code?: string;
            message?: string;
            details?: Record<string, unknown>;
          };
          throw new ApiError(
            500,
            d.code ?? "internal",
            d.message ?? "the stream failed",
            d.details,
          );
        }
        yield e as StreamEvent<T>;
      }
    },
    setCsrf(token) {
      api.csrf = token;
    },
  };
  return api;
}

export const unauthenticated = () => {
  throw new ApiError(401, "unauthenticated", "sign in first");
};

export const forbidden = () => {
  throw new ApiError(403, "forbidden", "not allowed");
};

// --- fixtures -----------------------------------------------------------------------------------------------

const ALL = [
  "insights:read",
  "sql:read",
  "pii:read",
  "events:read",
  "users:read",
  "cohorts:read",
  "flags:read",
  "flags:write",
  "experiments:read",
  "experiments:write",
  "scripts:read",
  "jobs:read",
  "config:read",
  "secrets:read",
  "connectors:read",
  "computed:read",
  "pipelines:read",
  "data:export",
  "projects:read",
];

export function env(slug: string, kind: MeEnv["kind"] = "development"): MeEnv {
  return { id: `env_${slug}`, slug, name: slug[0].toUpperCase() + slug.slice(1), kind };
}

export function project(slug: string, envs: MeEnv[], permissions = ALL): MeProject {
  return {
    id: `prj_${slug}`,
    slug,
    name: slug.toUpperCase(),
    timezone: "UTC",
    role: "developer",
    permissions,
    environments: envs,
  };
}

export function org(slug: string, projects: MeProject[], role = "member"): MeOrg {
  return {
    id: `org_${slug}`,
    slug,
    name: `${slug[0].toUpperCase()}${slug.slice(1)} Inc`,
    role,
    permissions: [],
    projects,
  };
}

/** A signed-in member of org `acme` → project `app` → envs `production` (production) and `staging`. */
export function me(overrides: Partial<Me> = {}): Me {
  return {
    member: { id: "mem_1", email: "ada@example.com", name: "Ada Lovelace" },
    orgs: [
      org("acme", [project("app", [env("production", "production"), env("staging", "staging")])]),
    ],
    csrf_token: "csrf-1",
    session: { id: "mss_1", expires_at: "2026-12-06T00:00:00Z", sudo_until: null },
    features: {},
    ...overrides,
  };
}

/** Handlers for a signed-in member: `/me` and `/instance`. */
export function signedIn(m: Me = me()) {
  return {
    "GET /me": () => m,
    "GET /instance": () => ({
      version: "0.1.0",
      auth_methods: ["password"],
      setup_required: false,
      source_url: null,
    }),
  };
}
