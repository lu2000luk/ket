// The Cloudflare page of an environment (28 §8, #588): title and tabs, the connection it looks at (`?connection=` picks
// among several), and the connect dialog any tab can open on a step of its own.
import { useNavigate, useSearch } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { HideWhenEmpty, type PageTab } from "@/components/page";
import { SettingsPage } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { type MessageKey, t } from "@/lib/i18n";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import type { Conn, Step } from "./connect";
import { ConnectCloudflare, mayConnect } from "./launcher";
import { type Install, useConnections } from "./parts";

export interface CfContext {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  /** what the org-scoped Ops take to find a connection of the org, the project or the environment */
  scope: { org_id: string; project_id: string; env_id: string };
  /** `/acme/shop/production` */
  base: string;
  install: Install | null;
  conn: Conn | null;
  /** integrations:admin where the connection lives: what changes Cloudflare through it */
  admin: boolean;
  /** integrations:write there: the connection's own settings */
  edit: boolean;
  /** integrations:write here */
  write: boolean;
  /** that and keys:write: destinations and jobs, whose keys Ket issues */
  mint: boolean;
  remove: boolean;
  track: boolean;
  /** monitors:write for the whole org: a connection's tracked Workers are read, dropped and backfilled there */
  monitors: boolean;
  /** whether a destination or job of this connection (none: a pasted one) may be changed */
  manages: (integrationId: string | null | undefined) => boolean;
  connect: (open?: { step?: Step; picked?: string[] }) => void;
}

/** `?connection=` as the routes read it; `retainSearchParams` keeps it across the tabs. */
export const connectionSearch = (s: Record<string, unknown>): { connection?: string } =>
  typeof s.connection === "string" && s.connection ? { connection: s.connection } : {};

const TABS: [MessageKey, string, boolean][] = [
  ["cf.tab_overview", "", false],
  ["cf.tab_workers", "/workers", true],
  ["cf.tab_logpush", "/logpush", false],
  ["cf.tab_metrics", "/metrics", true],
  ["cf.tab_zones", "/zones", true],
];

export function CloudflarePage({
  org,
  project,
  env,
  needsConnection = false,
  actions,
  children,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  needsConnection?: boolean;
  actions?: (c: CfContext) => ReactNode;
  children: (c: CfContext) => ReactNode;
}) {
  const { connection } = useSearch({ strict: false }) as { connection?: string };
  const navigate = useNavigate();
  const scope = { org_id: org.id, project_id: project.id, env_id: env.id };
  const q = useConnections(scope);
  const installs = q.data?.integrations ?? [];
  const install =
    installs.find((i) => i.id === connection || i.name === connection) ?? installs[0] ?? null;
  const [dialog, setDialog] = useState<{ step?: Step; picked?: string[] } | null>(null);
  const [open, setOpen] = useState(false);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const root = `${base}/settings/integrations/cloudflare`;
  const accounts = (install?.config as { account_ids?: string[] } | undefined)?.account_ids ?? [];
  const home = (i: Install | null) => (i?.scope === "org" ? org : project);
  const c: CfContext = {
    org,
    project,
    env,
    scope,
    base,
    install,
    conn: install
      ? {
          id: install.id ?? "",
          name: install.name ?? "",
          accounts: accounts.map((id) => ({ id })),
        }
      : null,
    admin: can(home(install), "integrations:admin"),
    edit: can(home(install), "integrations:write"),
    write: can(project, "integrations:write"),
    mint: mayConnect(org, env.id),
    remove: can(project, "integrations:delete"),
    track: can(project, "monitors:write"),
    monitors: can(org, "monitors:write"),
    manages: (id) => {
      const i = installs.find((x) => x.id === id);
      // a row whose connection is gone is a plain one
      return !i || can(home(i), "integrations:admin");
    },
    connect: (o = {}) => {
      setDialog(o);
      setOpen(true);
    },
  };
  const tabs: PageTab[] = TABS.filter(([, , api]) => !api || q.isPending || !!install).map(
    ([label, path], i) => ({ label: t(label), href: `${root}${path}`, exact: i === 0 }),
  );
  return (
    <SettingsPage
      loading={q.isPending}
      title={t("cf.title")}
      breadcrumb={[
        { label: t("nav.integrations"), href: `${base}/settings/integrations` },
        { label: t("cf.title") },
      ]}
      tabs={tabs}
      actions={
        <>
          {installs.length > 1 && (
            <Choice
              label={t("cf.connection")}
              value={install?.id ?? ""}
              options={installs.map((i) => ({ value: i.id ?? "", label: i.name ?? "" }))}
              onChange={(id) =>
                void navigate({ to: ".", search: { connection: id } as never, replace: true })
              }
            />
          )}
          {actions?.(c)}
        </>
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.isPending ? (
        <div role="status" aria-busy="true" className="col-span-full flex flex-col gap-4">
          <Skeleton className="h-24 w-full" />
          <Skeleton className="h-48 w-full" />
        </div>
      ) : needsConnection && !install ? (
        <EmptyState
          title={t("cf.needs_token")}
          action={
            c.mint && (
              <Button onClick={() => c.connect()}>
                <Plus aria-hidden />
                {t("cf.connect_cloudflare")}
              </Button>
            )
          }
        />
      ) : (
        children(c)
      )}
      <ConnectCloudflare
        // another start is another dialog, not the old one with its choices
        key={JSON.stringify(dialog)}
        org={org}
        envId={env.id}
        connection={dialog?.step ? (c.conn ?? undefined) : undefined}
        step={dialog?.step}
        picked={dialog?.picked}
        open={open}
        onOpenChange={setOpen}
      />
    </SettingsPage>
  );
}

/** The header's button that adds something; hidden while the page's empty state offers the same. */
export function AddButton({ onClick, children }: { onClick: () => void; children: string }) {
  return (
    <HideWhenEmpty>
      <Button onClick={onClick}>
        <Plus aria-hidden />
        {children}
      </Button>
    </HideWhenEmpty>
  );
}
