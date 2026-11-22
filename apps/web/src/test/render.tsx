// Renders a real route of the app (routeTree + router context) at `path` with a mocked API client.
import type { QueryClient } from "@tanstack/react-query";
import { createMemoryHistory, RouterProvider } from "@tanstack/react-router";
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { makeQueryClient } from "@/lib/query-client";
import { createAppRouter } from "@/router";
import { type MockApi, mockApi } from "./api";

export function testQueryClient(): QueryClient {
  const qc = makeQueryClient();
  qc.setDefaultOptions({
    queries: { retry: false, gcTime: Number.POSITIVE_INFINITY },
    mutations: { retry: false },
  });
  return qc;
}

export function renderRoute(path: string, opts: { api?: MockApi; queryClient?: QueryClient } = {}) {
  const api = opts.api ?? mockApi();
  const queryClient = opts.queryClient ?? testQueryClient();
  const router = createAppRouter({
    api,
    queryClient,
    history: createMemoryHistory({ initialEntries: [path] }),
    pendingMs: 0,
    pendingMinMs: 0,
  });
  const user = userEvent.setup();
  const view = render(<RouterProvider router={router} />);
  return { ...view, router, api, queryClient, user, screen };
}
