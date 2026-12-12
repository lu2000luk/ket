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
  useRouteLoaderData,
} from "react-router";
import type { Route } from "./+types/root";
import appCss from "./app.css?url";
import { locate } from "./content/locate.server.ts";
import { versionTo } from "./content/versions.ts";
import { withSecurity } from "./security.ts";

// every server response, documents and resource routes alike (30 §12.1)
export const middleware: Route.MiddlewareFunction[] = [
  async (_, next) => withSecurity(await next()),
];

export const links: Route.LinksFunction = () => [{ rel: "stylesheet", href: appCss }];

export async function loader({ request }: Route.LoaderArgs) {
  const { version, versions, site } = await locate(new URL(request.url).pathname);
  const latest = versions.find((v) => v.latest);
  return {
    base: site.base,
    tabs: site.tabs,
    /** the search index of this version (`latest`, `1.2`, `next`) */
    version: site.version,
    /** links in the shell go below this prefix (`v/1.2`) */
    prefix: version.prefix,
    label: version.version,
    /** the latest line, for the banner on older versions and `next` */
    latest: version.latest || !latest ? null : { label: latest.version },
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
  const root = useRouteLoaderData<typeof loader>("root");
  const missing = isRouteErrorResponse(error) && error.status === 404;
  // the page route's 404 names pages like the missing one (30 §15)
  const found: { to: string; title: string }[] =
    missing && Array.isArray(error.data?.suggestions) ? error.data.suggestions : [];
  return (
    <main className="mx-auto flex min-h-dvh max-w-[480px] flex-col justify-center gap-4 px-4">
      <title>{missing ? "Page not found · Ket docs" : "Error · Ket docs"}</title>
      <h1 className="font-semibold text-section">
        {missing ? "Page not found" : "Something went wrong"}
      </h1>
      {found.length > 0 && (
        <nav aria-label="Similar pages">
          <ul className="flex flex-col border-gray-400 border-y py-1">
            {found.map((s) => (
              <li key={s.to}>
                <Link
                  to={s.to}
                  className="flex min-h-8 items-center rounded-lg px-2 text-body text-muted-foreground outline-none hover:bg-gray-200 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                >
                  {s.title}
                </Link>
              </li>
            ))}
          </ul>
        </nav>
      )}
      <Link
        to={versionTo(root?.prefix ?? "", "")}
        className="text-body text-brand-text underline underline-offset-4"
      >
        Ket docs
      </Link>
    </main>
  );
}
