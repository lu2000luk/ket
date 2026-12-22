import { LucideProvider } from "lucide-react";
import { Children, cloneElement, isValidElement, type ReactNode, useEffect } from "react";
import {
  isRouteErrorResponse,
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
import bootJs from "./boot.js?url&no-inline";
import { NotFound } from "./components/not-found.tsx";
import { locate } from "./content/locate.server.ts";
import { versionTo } from "./content/versions.ts";
import { secure } from "./security.ts";

// every server response, resource routes included (30 §12.1)
export const middleware: Route.MiddlewareFunction[] = [async (_args, next) => secure(await next())];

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

interface ScriptProps {
  type?: string;
  rel?: string;
  href?: string;
  children?: ReactNode;
}

/** React Router's scripts with the app's entry left inert: boot.js starts it, with its preloads, when the reader first
 * reaches for a control. Prose needs no app, so its pages ship none (30 §16). */
function LateScripts() {
  const preload: string[] = [];
  const late = (nodes: ReactNode): ReactNode =>
    Children.map(nodes, (node) => {
      if (!isValidElement<ScriptProps>(node)) return node;
      const { type, rel, href, children } = node.props;
      if (rel === "modulepreload") {
        if (href) preload.push(href);
        return null;
      }
      if (type === "module")
        return cloneElement(node, {
          id: "app-entry",
          type: "text/plain",
          "data-preload": preload.join(" "),
        } as ScriptProps);
      return children ? cloneElement(node, undefined, late(children)) : node;
    });
  return late(Scripts({}));
}

export function Layout({ children }: { children: ReactNode }) {
  const base = import.meta.env.BASE_URL;
  // every control below is wired up: boot.js replays what it held
  useEffect(() => {
    window.dispatchEvent(new Event("ket:live"));
  }, []);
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
        <script id="boot" src={bootJs} data-base={base} defer />
        <Meta />
        <Links />
      </head>
      <body>
        <LucideProvider strokeWidth={1.5} nonScalingStroke>
          {children}
        </LucideProvider>
        <ScrollRestoration />
        {import.meta.env.DEV ? <Scripts /> : <LateScripts />}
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
  return <NotFound missing={missing} found={found} home={versionTo(root?.prefix ?? "", "")} />;
}
