import { type QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { createRouter, type RouterHistory, useRouter } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { NotFound, PageSkeleton, RouteError } from "@/components/states";
import { type Api, ApiProvider, createApi } from "@/lib/api";
import { makeQueryClient } from "@/lib/query-client";
import { createReachability } from "@/lib/reachability";
import { requestReauth } from "@/lib/reauth";
import { signedOut } from "@/lib/session";
import type { RouterContext } from "./routes/__root";
import { routeTree } from "./routeTree.gen";

/** Query and API providers for every route, from the router context. */
function Providers({ children }: { children: ReactNode }) {
  const { queryClient, api } = useRouter().options.context as RouterContext;
  return (
    <QueryClientProvider client={queryClient}>
      <ApiProvider api={api}>{children}</ApiProvider>
    </QueryClientProvider>
  );
}

/** The app router; tests pass a mocked `api` and a memory `history` (src/test/render.tsx). */
export function createAppRouter(
  opts: {
    api?: Api;
    queryClient?: QueryClient;
    history?: RouterHistory;
    pendingMs?: number;
    pendingMinMs?: number;
  } = {},
) {
  const queryClient = opts.queryClient ?? makeQueryClient();
  const api =
    opts.api ??
    createApi({
      // 08 §2.8: 401 anywhere → forget everything, back to sign-in with the way home
      onUnauthenticated: () => {
        signedOut(api, queryClient);
        const { pathname, href } = router.state.location;
        if (pathname !== "/login") void router.navigate({ to: "/login", search: { next: href } });
      },
      onReauthRequired: requestReauth,
      onUnreachable: (e) => reachability.down(e),
    });
  const router = createRouter({
    routeTree,
    history: opts.history,
    context: { queryClient, api } as RouterContext,
    scrollRestoration: true,
    defaultPreload: "intent",
    // data lives in the query cache; the router only orchestrates (08 §2.6)
    defaultPreloadStaleTime: 0,
    defaultPendingMs: opts.pendingMs ?? 150,
    // the router's own default; tests pass 0 so every navigation does not hold its skeleton for 500 ms
    defaultPendingMinMs: opts.pendingMinMs ?? 500,
    defaultPendingComponent: PageSkeleton,
    defaultErrorComponent: RouteError,
    defaultNotFoundComponent: NotFound,
    InnerWrap: Providers,
  });
  const reachability = createReachability({ api, queryClient, router });
  router.options.context.reachability = reachability;
  return router;
}

export function getRouter() {
  return createAppRouter();
}
