// TanStack Query option builders (08 §2.6), dependency-free: hand them to `useQuery`, `useMutation`,
// `ensureQueryData`, `invalidateQueries({predicate})`. Query keys are `[opName, input]`.
import type { Client, OpInput, OpName, OpOutput, PagedOpName } from "./client.ts";

export type OpQueryKey<N extends OpName> = readonly [N, OpInput<N>];

const SCOPE_IDS = ["org_id", "project_id", "env_id"] as const;

/** The query key of an Op call. */
export const opQueryKey = <N extends OpName>(name: N, input: OpInput<N>): OpQueryKey<N> => [
  name,
  input,
];

/** `{queryKey, queryFn}` for a read Op; the query's `signal` aborts the request. */
export function opQuery<N extends OpName>(client: Client, name: N, input: OpInput<N>) {
  return {
    queryKey: opQueryKey(name, input),
    queryFn: ({ signal }: { signal?: AbortSignal }): Promise<OpOutput<N>> =>
      client.op(name, input, { signal }),
  };
}

/** Infinite-query options for a list Op: `pageParam` is the `after` cursor, `next` the next one. */
export function opInfiniteQuery<N extends PagedOpName>(client: Client, name: N, input: OpInput<N>) {
  return {
    queryKey: [name, input, "infinite"] as const,
    initialPageParam: undefined as string | undefined,
    queryFn: ({
      pageParam,
      signal,
    }: {
      pageParam?: string;
      signal?: AbortSignal;
    }): Promise<OpOutput<N>> =>
      client.op(name, { ...input, ...(pageParam ? { after: pageParam } : {}) } as OpInput<N>, {
        signal,
      }),
    getNextPageParam: (last: OpOutput<N>): string | undefined =>
      (last as { next?: string | null }).next ?? undefined,
  };
}

/** `{mutationKey, mutationFn}` for a write Op. */
export function opMutation<N extends OpName>(client: Client, name: N) {
  return {
    mutationKey: [name] as const,
    mutationFn: (input: OpInput<N>): Promise<OpOutput<N>> => client.op(name, input),
  };
}

const resource = (name: string) => name.slice(0, name.indexOf("."));

/**
 * After `name` succeeded with `input`: a `predicate` for `invalidateQueries` matching every query of an Op of the
 * same resource (`flags.*`) whose scope ids (`org_id`, `project_id`, `env_id`) do not differ from the call's.
 */
export function invalidates(name: OpName, input: Record<string, unknown>) {
  const prefix = resource(name);
  return (query: { queryKey: readonly unknown[] }): boolean => {
    const [qName, qInput] = query.queryKey;
    if (typeof qName !== "string" || resource(qName) !== prefix) return false;
    const q = (qInput ?? {}) as Record<string, unknown>;
    return SCOPE_IDS.every(
      (k) => q[k] === undefined || input[k] === undefined || q[k] === input[k],
    );
  };
}

/**
 * For a change pushed on the `env:<env_id>` channel (`{"kinds":["flags"], ...}`): a predicate matching the queries
 * of those resources in that environment (and the ones without an environment, which may show it).
 */
export function invalidatesKinds(kinds: readonly string[], envId: string) {
  return (query: { queryKey: readonly unknown[] }): boolean => {
    const [qName, qInput] = query.queryKey;
    if (typeof qName !== "string" || !kinds.includes(resource(qName))) return false;
    const env = (qInput as Record<string, unknown> | undefined)?.env_id;
    return env === undefined || env === envId;
  };
}
