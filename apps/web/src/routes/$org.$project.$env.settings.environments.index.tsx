// `/settings/environments` (08 §2.5, P): the project's environments, create one.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link } from "@tanstack/react-router";
import { useState } from "react";
import {
  envKinds,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/environments/")({
  component: Environments,
});

function Environments() {
  const { org, project, env } = Route.useRouteContext();
  const [open, setOpen] = useState(false);
  const q = useOpQuery<Schemas["EnvironmentsListOutput"]>("environments.list", {
    project_id: project.id,
    limit: 200,
  });
  const create = useSave("environments.create", () => setOpen(false));
  const base = `/${org.slug}/${project.slug}/${env.slug}/settings/environments`;
  const admin = can(project, "projects:admin");
  const byId = new Map((q.data?.environments ?? []).map((e) => [e.id, e]));

  return (
    <SettingsPage
      title={t("nav.environments")}
      actions={admin && <Button onClick={() => setOpen(true)}>{t("settings.env_create")}</Button>}
    >
      <Section>
        <Loaded q={q}>
          {(d) => (
            <Table aria-label={t("nav.environments")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("settings.name")}</TableHead>
                  <TableHead>{t("settings.slug")}</TableHead>
                  <TableHead>{t("settings.kind")}</TableHead>
                  <TableHead>{t("settings.retention")}</TableHead>
                  <TableHead>{t("settings.identity_link")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.environments ?? []).map((e) => (
                  <TableRow key={e.id}>
                    <TableCell>
                      <Link className="underline" to={`${base}/${e.id}` as "/"}>
                        {e.name}
                      </Link>
                    </TableCell>
                    <TableCell className="font-mono">{e.slug}</TableCell>
                    <TableCell>
                      <Badge variant={e.kind === "production" ? "error" : "outline"}>
                        {e.kind ? t(`env.${e.kind}`) : "—"}
                      </Badge>
                    </TableCell>
                    <TableCell className="tabular-nums">
                      {t("settings.days", { n: e.retention_days ?? 0 })}
                    </TableCell>
                    <TableCell>
                      {e.identity_link_env_id
                        ? (byId.get(e.identity_link_env_id)?.name ?? e.identity_link_env_id)
                        : "—"}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </Loaded>
      </Section>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup>
          <DialogHeader>
            <DialogTitle>{t("settings.env_create")}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <SettingsForm
              value={{ kind: "development" }}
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
              ]}
              onSave={(c) =>
                create.mutate({
                  project_id: project.id,
                  kind: "development",
                  ...c,
                  // the slug derives from the name unless set; an underivable one comes back as the server's error
                  slug: c.slug ?? envSlug(String(c.name ?? "")),
                })
              }
            />
          </DialogPanel>
        </DialogPopup>
      </Dialog>
    </SettingsPage>
  );
}

const envSlug = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 63);
