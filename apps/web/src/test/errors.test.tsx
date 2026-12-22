// #616: the shared error component (what, why, fix) in its three places, and Ket going away and coming back.
import { QueryClient } from "@tanstack/react-query";
import { act, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ErrorFix } from "@/components/error-fix";
import { QueryError } from "@/components/states";
import { ToastProvider } from "@/components/ui/toast";
import { ApiError, createApi } from "@/lib/api";
import { docsPath, explainError, fixPath } from "@/lib/errors";
import { t } from "@/lib/i18n";
import { createReachability } from "@/lib/reachability";
import { toast } from "@/lib/toast";
import { me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const forbidden = new ApiError(
  403,
  "forbidden",
  "not allowed",
  { permission: "flags:write" },
  {
    cause: "This needs the permission `flags:write`.",
    fix: {
      text: "Ask an admin.",
      page: { path: "/$org/settings/api-keys", label: "API keys" },
      docs: "admin/troubleshooting.md#sign-in",
    },
  },
);

describe("what an error says", () => {
  it("fills the fix's page from the route, or leaves it out", () => {
    expect(fixPath("/$org/settings/members", { org: "acme" })).toBe("/acme/settings/members");
    expect(fixPath("/$org/$project/$env/flags", { org: "acme" })).toBeNull();
    expect(docsPath("hosting/a.md#b")).toBe("/docs/hosting/a#b");
  });

  it("shows failing fields instead of the general cause", () => {
    const e = new ApiError(
      400,
      "invalid_input",
      "invalid input",
      {
        errors: [{ path: "/key", message: "is required" }],
      },
      { cause: "general", fix: { text: "general" } },
    );
    expect(explainError(e)).toMatchObject({ cause: null, fields: ["key: is required"] });
  });

  it("tells an old tab to reload", () => {
    const e = new TypeError("Failed to fetch dynamically imported module: /assets/x.js");
    render(<QueryError error={e} />);
    screen.getByText(t("error.chunk"));
    screen.getByRole("button", { name: t("error.reload") });
  });

  it("renders message, cause, fix, command and a text error", () => {
    const e = new ApiError(
      503,
      "unavailable",
      "no database",
      {},
      {
        cause: "It is down.",
        fix: { text: "Start it.", command: "ket doctor", setting: "KET_DATABASE_URL" },
      },
    );
    const { rerender } = render(<ErrorFix error={e} />);
    screen.getByText("no database");
    screen.getByText("It is down. Start it.");
    screen.getByText("ket doctor");
    screen.getByText("KET_DATABASE_URL");
    rerender(<ErrorFix error="too big" />);
    screen.getByText("too big");
    rerender(<ErrorFix error={null} />);
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("a 403 page names the permission and links the page that solves it", async () => {
    const api = mockApi({
      requests: signedIn(me({ orgs: [org("acme", [project("app", [])])] })),
      ops: {
        "members.list": () => {
          throw forbidden;
        },
      },
    });
    const view = renderRoute("/acme/settings/members", { api });
    await view.findByText(/flags:write/);
    const link = await view.findByRole("link", { name: "Open API keys" });
    expect(link.getAttribute("href")).toBe("/acme/settings/api-keys");
  });

  it("an error toast carries the cause and the fix", async () => {
    render(<ToastProvider>{null}</ToastProvider>);
    act(() => void toast.error(forbidden));
    await screen.findByText(/This needs the permission/);
    // what happened is the title, said once
    const said = screen.getAllByText(forbidden.message);
    expect(said).toHaveLength(1);
    expect(said[0]?.closest("[data-slot=toast-title]")).toBeTruthy();
  });
});

describe("Ket cannot be reached", () => {
  afterEach(() => vi.useRealTimers());

  it("explains it once, retries, and refetches what failed when Ket is back", async () => {
    let up = false;
    const fetch = vi.fn(async () => {
      if (!up) throw new TypeError("Failed to fetch");
      return new Response("{}", { headers: { "content-type": "application/json" } });
    });
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    const router = { state: { matches: [{ status: "error" }] }, invalidate: vi.fn() };
    const api = createApi({ fetch, onUnreachable: (e) => reach.down(e) });
    const reach = createReachability({ api, queryClient, router: router as never });
    const queryFn = () => api.request("GET", "/x");
    render(<ToastProvider>{null}</ToastProvider>);
    await queryClient.fetchQuery({ queryKey: ["x"], queryFn }).catch(() => {});
    await screen.findByText(/^Ket cannot be reached/);
    screen.getByText(/docker compose ps ket/);
    up = true;
    act(() => screen.getByText(t("state.retry_now")).click());
    await screen.findByText(t("state.reachable"));
    await waitFor(() => expect(queryClient.getQueryState(["x"])?.status).toBe("success"));
    expect(router.invalidate).toHaveBeenCalledOnce();
  });

  it("stays silent when the next probe answers", async () => {
    let calls = 0;
    const fetch = vi.fn(async () => {
      if (calls++ === 0) throw new TypeError("Failed to fetch");
      return new Response("{}", { headers: { "content-type": "application/json" } });
    });
    const queryClient = new QueryClient();
    const router = { state: { matches: [] }, invalidate: vi.fn() };
    const api = createApi({ fetch, onUnreachable: (e) => reach.down(e) });
    const reach = createReachability({ api, queryClient, router: router as never });
    render(<ToastProvider>{null}</ToastProvider>);
    await api.request("GET", "/x").catch(() => {});
    await waitFor(() => expect(calls).toBe(2));
    expect(screen.queryByText(/cannot be reached/)).toBeNull();
  });
});
