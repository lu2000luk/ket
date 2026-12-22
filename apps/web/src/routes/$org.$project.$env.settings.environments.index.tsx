// `/settings/environments` (08 §2.5, P): the project's environments, create one.

import type { Schemas } from "@ket/api";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ArrowRightLeft, Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  EnvKind,
  envKinds,
  envSwitchFields,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can, ENV_SWITCHES, switchDefaults } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/environments/")({
  component: Environments,
});

type Env = NonNullable<Schemas["EnvironmentsListOutput"]["environments"]>[number];

function Environments() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [open, setOpen] = useState(false);
  const q = useOpPages<Schemas["EnvironmentsListOutput"]>("environments.list", {
    project_id: project.id,
    limit: 200,
  });
  const create = useSave("environments.create", () => setOpen(false));
  const base = `/${org.slug}/${project.slug}/${env.slug}/settings/environments`;
  const admin = can(project, "projects:admin");
  const byId = new Map(
    (q.data?.pages.flatMap((p) => p.environments ?? []) ?? []).map((e) => [e.id, e]),
  );
  const columns: Column<Env>[] = [
    {
      id: "name",
      header: t("settings.name"),
      cell: (e) => (
        <span className="flex min-w-0 items-center gap-2">
          <Link
            className="truncate rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            to={`${base}/${e.id}` as "/"}
          >
            {e.name}
          </Link>
          {e.id === env.id && <StatusBadge tone="brand" label={t("settings.current_env")} />}
        </span>
      ),
    },
    {
      id: "slug",
      header: t("settings.slug"),
      cell: (e) => <span className="font-mono text-mono">{e.slug}</span>,
    },
    { id: "kind", header: t("settings.kind"), cell: (e) => <EnvKind kind={e.kind} /> },
    {
      id: "retention",
      header: t("settings.retention"),
      numeric: true,
      unit: t("settings.days_unit"),
      cell: (e) => (e.retention_days == null ? "—" : formatNumber(e.retention_days)),
    },
    {
      id: "link",
      header: t("settings.identity_link"),
      cell: (e) =>
        e.identity_link_env_id ? (
          (byId.get(e.identity_link_env_id)?.name ?? e.identity_link_env_id)
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];

  return (
    <SettingsPage
      title={t("nav.environments")}
      actions={
        admin && (
          <Button onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("settings.env_create")}
          </Button>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="environments"
          label={t("nav.environments")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.environments ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(e) => e.id ?? ""}
          controls={false}
          onOpen={(e) => void navigate({ href: `${base}/${e.id}` })}
          rowActions={(e) => [
            e.id !== env.id && {
              id: "switch",
              label: t("settings.env_switch"),
              icon: <ArrowRightLeft aria-hidden />,
              href: `/${org.slug}/${project.slug}/${e.slug}`,
            },
            copyAction("copy-name", t("settings.copy_slug"), e.slug ?? ""),
          ]}
        />
      )}
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetPopup className="[--sheet-w:32rem]">
          <SheetHeader>
            <SheetTitle>{t("settings.env_create")}</SheetTitle>
          </SheetHeader>
          <SheetBody>
            <SettingsForm
              layout="plain"
              value={{ kind: "development", ...switchDefaults("custom") }}
              pending={create.isPending}
              saveLabel={t("settings.create")}
              fields={[
                { name: "name", label: t("settings.name"), kind: "text", required: true },
                {
                  name: "slug",
                  label: t("settings.slug"),
                  kind: "text",
                  help: t("settings.slug_help"),
                  optional: true,
                },
                { name: "kind", label: t("settings.kind"), kind: "select", options: envKinds() },
                {
                  name: "retention_days",
                  label: t("settings.retention_days"),
                  kind: "number",
                  min: 1,
                  placeholder: "365",
                  optional: true,
                },
                // a custom environment states every behaviour switch; the built-in kinds imply them
                ...envSwitchFields((d) => d.kind === "custom"),
              ]}
              onSave={(c) => {
                const rest = Object.fromEntries(
                  Object.entries(c).filter(
                    ([k]) => !(ENV_SWITCHES as readonly string[]).includes(k),
                  ),
                );
                const behaviour = Object.fromEntries(
                  ENV_SWITCHES.map((k) => [
                    k,
                    (c[k] as boolean | undefined) ?? switchDefaults("custom")[k],
                  ]),
                );
                create.mutate({
                  project_id: project.id,
                  kind: "development",
                  ...rest,
                  ...(c.kind === "custom" ? { behaviour } : {}),
                  // the slug derives from the name unless set; an underivable one comes back as the server's error
                  slug: c.slug ?? envSlug(String(c.name ?? "")),
                });
              }}
            />
          </SheetBody>
        </SheetPopup>
      </Sheet>
    </SettingsPage>
  );
}

const envSlug = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 63);
