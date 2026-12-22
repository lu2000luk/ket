import { CSPProvider } from "@base-ui/react/csp-provider";
import monoFont from "@fontsource-variable/geist-mono/files/geist-mono-latin-wght-normal.woff2?url";
import sansFont from "@fontsource-variable/inter/files/inter-latin-opsz-normal.woff2?url";
import type { QueryClient } from "@tanstack/react-query";
import {
  createRootRouteWithContext,
  HeadContent,
  Outlet,
  Scripts,
  useRouter,
} from "@tanstack/react-router";
import { LucideProvider } from "lucide-react";
import { type ReactNode, useEffect } from "react";
import { ReauthDialog } from "@/components/shell/reauth-dialog";
import { NotFound, RouteError } from "@/components/states";
import { ToastProvider } from "@/components/ui/toast";
import { TIP_DELAY, TooltipProvider } from "@/components/ui/tooltip";
import type { Api } from "@/lib/api";
import { watchInputMode } from "@/lib/input-mode";
import type { Reachability } from "@/lib/reachability";
import { onTabMessage, signedOut } from "@/lib/session";
import { apply, watchSystemTheme } from "@/lib/theme";
import appCss from "../styles.css?url";

export interface RouterContext {
  queryClient: QueryClient;
  api: Api;
  /** the lasting "Ket cannot be reached" toast and its recovery */
  reachability?: Reachability;
}

export const Route = createRootRouteWithContext<RouterContext>()({
  head: () => ({
    meta: [
      { charSet: "utf-8" },
      { name: "viewport", content: "width=device-width, initial-scale=1" },
      { title: "Ket" },
    ],
    links: [
      { rel: "stylesheet", href: appCss },
      // the two files every page uses, before the CSS that names them is parsed
      ...[sansFont, monoFont].map((href) => ({
        rel: "preload",
        as: "font",
        type: "font/woff2",
        crossOrigin: "anonymous" as const,
        href,
      })),
    ],
    // 08 §2.10: theme before first paint, no inline script
    scripts: [{ src: "/assets/theme.js" }],
  }),
  shellComponent: RootDocument,
  component: RootComponent,
  errorComponent: RouteError,
  notFoundComponent: NotFound,
});

function RootDocument({ children }: { children: ReactNode }) {
  return (
    <html lang="en">
      <head>
        <HeadContent />
      </head>
      <body>
        <CSPProvider disableStyleElements>{children}</CSPProvider>
        <Scripts />
      </body>
    </html>
  );
}

function RootComponent() {
  const router = useRouter();
  const { api, queryClient } = Route.useRouteContext();

  useEffect(() => {
    apply();
    const unwatch = watchSystemTheme();
    const unwatchInput = watchInputMode();
    const unreach = (router.options.context as RouterContext).reachability?.watch();
    // 08 §2.8 multi-tab: a sign-out elsewhere signs this tab out too
    const unlisten = onTabMessage((msg) => {
      if (msg.type === "logout") {
        signedOut(api, queryClient);
        void router.navigate({ to: "/login" });
      }
    });
    return () => {
      unwatch();
      unwatchInput();
      unreach?.();
      unlisten();
    };
  }, [api, queryClient, router]);

  return (
    // DESIGN.md "Icons": a 1.5 CSS px stroke at every icon size (Lucide scales its stroke with the size otherwise)
    <LucideProvider strokeWidth={1.5} nonScalingStroke>
      <ToastProvider>
        {/* 500 ms before the first tooltip in content (200 on chrome, `ChromeTips`), then neighbours open
            instantly while one is open or for 300 ms after it closes */}
        <TooltipProvider delay={TIP_DELAY.content} timeout={TIP_DELAY.group}>
          <Outlet />
          <ReauthDialog />
        </TooltipProvider>
      </ToastProvider>
    </LucideProvider>
  );
}
