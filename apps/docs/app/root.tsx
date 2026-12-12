import { LucideProvider } from "lucide-react";
import type { ReactNode } from "react";
import {
  isRouteErrorResponse,
  Link,
  Links,
  Meta,
  Outlet,
  Scripts,
  ScrollRestoration,
  useRouteError,
} from "react-router";
import type { Route } from "./+types/root";
import appCss from "./app.css?url";
import { getSite } from "./content/store.server.ts";

export const links: Route.LinksFunction = () => [{ rel: "stylesheet", href: appCss }];

export async function loader() {
  const site = await getSite();
  return {
    base: site.base,
    tabs: site.tabs,
    version: site.version,
    // the no-JS search page needs the server (30 §9, §12.1)
    searchPage: process.env.DOCS_TARGET !== "static",
    repoUrl: process.env.DOCS_REPO_URL || null,
    contributing: Object.hasOwn(site.pages, "development") ? "development" : null,
  };
}

export function Layout({ children }: { children: ReactNode }) {
  const base = import.meta.env.BASE_URL;
  return (
    <html lang="en" suppressHydrationWarning>
      <head>
        <meta charSet="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="color-scheme" content="light dark" />
        {/* try-it panels answer from the in-browser mock: nothing may connect off the origin */}
        <meta httpEquiv="Content-Security-Policy" content="connect-src 'self'" />
        <link rel="icon" href="data:," />
        {/* blocking on purpose: switches, the `js` class and the theme apply before the body paints (30 §12.4) */}
        <script src={`${base}_config.js`} />
        <Meta />
        <Links />
      </head>
      <body>
        <LucideProvider strokeWidth={1.5} nonScalingStroke>
          {children}
        </LucideProvider>
        <ScrollRestoration />
        <Scripts />
      </body>
    </html>
  );
}

export default function App() {
  return <Outlet />;
}

export function ErrorBoundary() {
  const error = useRouteError();
  const missing = isRouteErrorResponse(error) && error.status === 404;
  return (
    <main className="mx-auto flex min-h-dvh max-w-[480px] flex-col justify-center gap-3 px-4">
      <title>{missing ? "Page not found · Ket docs" : "Error · Ket docs"}</title>
      <h1 className="font-semibold text-section">
        {missing ? "Page not found" : "Something went wrong"}
      </h1>
      <Link to="/" className="text-body text-brand-text underline underline-offset-4">
        Ket docs
      </Link>
    </main>
  );
}
