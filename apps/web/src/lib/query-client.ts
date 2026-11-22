import { QueryClient } from "@tanstack/react-query";
import { retryQuery } from "./api";

// 08 §2.6 defaults: definitions fresh 30 s (per query), gc 5 min, no focus refetch unless a list asks for it
export function makeQueryClient() {
  return new QueryClient({
    defaultOptions: {
      queries: { gcTime: 5 * 60_000, retry: retryQuery, refetchOnWindowFocus: false },
      mutations: { retry: false },
    },
  });
}
