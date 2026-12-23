// TanStack Query helpers over the Op client (08 §2.6): query key = [opName, input]; a successful mutation
// invalidates every query of the same resource (`flags.*`) in the same scope ids.
import {
  type QueryClient,
  type QueryKey,
  queryOptions,
  type UseMutationOptions,
  type UseQueryOptions,
  useMutation,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { createContext, type ReactNode, useContext } from "react";
import { type Api, ApiError, type OpInput, type OpName } from "./client";

const ApiContext = createContext<Api | null>(null);

export function ApiProvider({ api, children }: { api: Api; children: ReactNode }) {
  return <ApiContext.Provider value={api}>{children}</ApiContext.Provider>;
}

export function useApi(): Api {
  const api = useContext(ApiContext);
  if (!api) throw new Error("useApi outside <ApiProvider>");
  return api;
}

const SCOPE_KEYS = ["org_id", "project_id", "env_id"] as const;
const resource = (name: string) => name.split(".")[0];
// resources whose rows show up in another resource's lists (the catalog shows each model's direct access)
const SHOWN_IN: Record<string, string[]> = {
  ai_direct_models: ["ai_catalog"],
  // Railway (#575): a change on one tab shows on the status, streams and replica lists of the others
  railway: ["railway_services", "railway_metrics", "railway_settings"],
  railway_services: ["railway_metrics", "railway"],
  railway_scale: ["railway_replicas", "railway"],
  railway_roles: ["railway", "railway_replicas"],
  railway_settings: ["railway", "railway_scale"],
  railway_limits: ["railway_settings", "railway_scale"],
  railway_oauth: ["railway"],
  railway_autoscale: ["railway_scale"],
  integrations: ["railway", "cloudflare"],
  // Cloudflare (#588): connecting makes an integration, and each part shows on the others' lists and the status
  cloudflare: [
    "integrations",
    "cloudflare_destinations",
    "cloudflare_logpush",
    "cloudflare_workers",
    "cloudflare_zones",
    "cloudflare_metrics",
  ],
  cloudflare_destinations: ["cloudflare", "cloudflare_workers"],
  cloudflare_logpush: ["cloudflare"],
  cloudflare_workers: ["cloudflare", "cloudflare_destinations", "cloudflare_metrics"],
  cloudflare_metrics: ["cloudflare_workers"],
  // a Tail Worker is a destination, and its Workers show it
  cloudflare_tail: ["cloudflare", "cloudflare_destinations", "cloudflare_workers"],
  // legal (22 §18): sending, signing and publishing move the document, its list and the lists about it
  legal_envelopes: ["legal_documents"],
  legal_documents: ["legal_envelopes", "subprocessors"],
  legal_requests: ["legal_documents", "legal_envelopes", "legal_request_pages"],
  subprocessors: ["legal_documents", "legal_facts"],
};
// results of analytics runs, not definitions: a save must not re-run a (possibly minutes-long) query
const COMPUTE = new Set([
  "insights.query",
  "insights.query_result",
  "insights.web",
  "revenue.query",
  // the models.dev import's dry-run plan and source list: the import itself must not refetch them
  "ai_catalog.import",
  "ai_catalog.import_sources",
]);

/** List Ops refetch on window focus; definitions stay fresh 30 s (08 §2.6). */
export function opQuery<T>(api: Api, name: OpName, input: OpInput = {}) {
  return queryOptions({
    queryKey: [name, input] as QueryKey,
    queryFn: ({ signal }) => api.op<T>(name, input, { signal }),
    staleTime: 30_000,
    refetchOnWindowFocus: /\.list/.test(name),
  });
}

export function useOpQuery<T>(
  name: OpName,
  input: OpInput = {},
  opts: Omit<UseQueryOptions<T, Error, T, QueryKey>, "queryKey" | "queryFn"> = {},
) {
  const api = useApi();
  return useQuery({ ...opQuery<T>(api, name, input), ...opts });
}

/** Invalidates the queries of `name`'s resource whose scope ids do not contradict `input`'s. */
export function invalidateOp(qc: QueryClient, name: string, input: OpInput = {}) {
  return qc.invalidateQueries({
    predicate: (q) => {
      const [n, i] = q.queryKey as [unknown, OpInput | undefined];
      if (typeof n !== "string" || COMPUTE.has(n)) return false;
      // the "Changed by the agent" line of an object goes when anyone else changes it
      const same =
        resource(n) === resource(name) ||
        SHOWN_IN[resource(name)]?.includes(resource(n)) ||
        (n === "agent.changes_get" && i?.resource_type === resource(name));
      if (!same) return false;
      return SCOPE_KEYS.every((k) => !i?.[k] || !input[k] || i[k] === input[k]);
    },
  });
}

export function useOpMutation<T = unknown, I extends OpInput = OpInput>(
  name: OpName,
  opts: Omit<UseMutationOptions<T, Error, I>, "mutationFn"> = {},
) {
  const api = useApi();
  const qc = useQueryClient();
  return useMutation<T, Error, I>({
    ...opts,
    mutationFn: (input) => api.op<T>(name, input),
    onSuccess: async (data, input, ...rest) => {
      // not awaited: the caller's onSuccess (navigate, toast, close) must not wait on refetches
      void invalidateOp(qc, name, input);
      await opts.onSuccess?.(data, input, ...rest);
    },
  });
}

/** Retry GETs twice on 5xx/network errors, never on 4xx (08 §2.6). */
export function retryQuery(count: number, err: unknown) {
  if (err instanceof ApiError && err.status < 500 && !err.unreachable) return false;
  return count < 2;
}
