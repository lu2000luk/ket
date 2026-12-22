// "Failed to fetch" explained, and undone by itself (#616). A call without an answer lands here; one probe later (so a
// page being left or a single lost packet stays silent) a lasting toast names the address, why nothing answers and how
// to check it. It probes on, also at once when the browser is online or the tab visible again, and when Ket answers it
// closes and refetches what had failed.
import type { QueryClient } from "@tanstack/react-query";
import type { AnyRouter } from "@tanstack/react-router";
import { createElement } from "react";
import { FixSteps } from "@/components/error-fix";
import { Button } from "@/components/ui/button";
import { toastManager } from "@/components/ui/toast";
import { type Api, ApiError } from "./api";
import type { Explained } from "./errors";
import { t } from "./i18n";

const FIRST_MS = 1000;
const MAX_MS = 10_000;

export interface Reachability {
  /** a call got no answer */
  down(e: ApiError): void;
  /** listens to the browser's online, offline and visibility events; returns the cleanup */
  watch(): () => void;
}

export function createReachability(ctx: {
  api: Pick<Api, "request">;
  queryClient: QueryClient;
  router: Pick<AnyRouter, "invalidate" | "state">;
}): Reachability {
  let error: ApiError | null = null;
  let toastId: string | null = null;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let delay = FIRST_MS;
  let probing = false;

  const explained = (e: ApiError): Pick<Explained, "message" | "cause" | "fix" | "fields"> =>
    globalThis.navigator?.onLine === false
      ? {
          message: t("error.offline"),
          cause: t("error.offline_cause"),
          fix: { text: t("error.offline_fix") },
          fields: [],
        }
      : { message: e.message, cause: e.cause, fix: e.fix, fields: [] };

  function show(e: ApiError) {
    const x = explained(e);
    const content = {
      type: "error",
      title: x.message,
      description: createElement(
        "span",
        { className: "flex min-w-0 flex-col gap-1.5" },
        createElement(FixSteps, { explained: x, offline: true }),
        createElement(
          "span",
          { className: "flex items-center justify-between gap-2 text-muted-foreground" },
          t("state.reconnecting"),
          createElement(
            Button,
            { size: "xs", variant: "outline", onClick: tryNow },
            t("state.retry_now"),
          ),
        ),
      ),
      timeout: 0,
    };
    if (toastId) return toastManager.update(toastId, content);
    const id = toastManager.add({
      ...content,
      // swiped away: it stays away until Ket was back once
      onRemove: () => {
        if (toastId === id) toastId = null;
      },
    });
    toastId = id;
  }

  function tryNow() {
    // the icon turns while the probe runs, so the click shows
    if (toastId) toastManager.update(toastId, { type: "loading" });
    void probe();
  }

  async function probe() {
    if (!error || probing) return;
    probing = true;
    clearTimeout(timer);
    try {
      await ctx.api.request("GET", "/instance");
      up();
    } catch (e) {
      // any answer of Ket itself, also an error, means it is back
      if (e instanceof ApiError && e.unreachable) {
        error = e;
        if (delay === FIRST_MS || toastId) show(e);
        timer = setTimeout(() => void probe(), delay);
        delay = Math.min(delay * 2, MAX_MS);
      } else up();
    } finally {
      probing = false;
    }
  }

  function up() {
    error = null;
    delay = FIRST_MS;
    clearTimeout(timer);
    if (toastId) {
      toastManager.update(toastId, {
        type: "success",
        title: t("state.reachable"),
        description: undefined,
        timeout: 3000,
      });
      toastId = null;
    }
    void ctx.queryClient.refetchQueries({ predicate: (q) => q.state.status === "error" });
    if (ctx.router.state.matches.some((m) => m.status === "error")) void ctx.router.invalidate();
  }

  return {
    down(e) {
      if (error) return;
      error = e;
      void probe();
    },
    watch() {
      const check = () => {
        if (document.visibilityState === "visible") void probe();
      };
      const offline = () => {
        error ??= ApiError.from(ApiError.fromNetwork(new Error("offline"), ""));
        void probe();
      };
      window.addEventListener("online", check);
      window.addEventListener("offline", offline);
      document.addEventListener("visibilitychange", check);
      return () => {
        clearTimeout(timer);
        window.removeEventListener("online", check);
        window.removeEventListener("offline", offline);
        document.removeEventListener("visibilitychange", check);
      };
    },
  };
}
