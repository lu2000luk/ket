// Org / project / environment switcher (08 §1 [added], §2.5): the env switch keeps project-level sub-paths.
import { useLocation, useNavigate } from "@tanstack/react-router";
import { ChevronsUpDown } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { t } from "@/lib/i18n";
import { defaultEnv, switchEnvPath } from "@/lib/paths";
import { broadcast } from "@/lib/session";
import type { Scope } from "./app-shell";

export function EnvSwitcher({ scope }: { scope: Scope }) {
  const navigate = useNavigate();
  const { pathname } = useLocation();
  const { me, org, project, env } = scope;
  const go = (href: string) => void navigate({ href });

  return (
    <nav aria-label={t("switcher.label")} className="flex min-w-0 items-center gap-1">
      <Menu>
        <MenuTrigger
          render={
            <Button
              variant="ghost"
              size="sm"
              className="min-w-0"
              aria-label={t("switcher.org", { name: org?.name ?? "" })}
            />
          }
        >
          <span className="max-w-40 truncate">{org?.name ?? t("switcher.choose_org")}</span>
          <ChevronsUpDown aria-hidden />
        </MenuTrigger>
        <MenuPopup align="start" className="max-w-80">
          <MenuRadioGroup value={org?.slug ?? ""} onValueChange={(slug: string) => go(`/${slug}`)}>
            <MenuGroupLabel>{t("switcher.orgs")}</MenuGroupLabel>
            {me.orgs.map((o) => (
              <MenuRadioItem key={o.id} value={o.slug}>
                {o.name}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
      {org && (
        <>
          <span aria-hidden className="text-muted-foreground">
            /
          </span>
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="ghost"
                  size="sm"
                  className="min-w-0"
                  aria-label={t("switcher.project", { name: project?.name ?? "" })}
                />
              }
            >
              <span className="max-w-40 truncate">
                {project?.name ?? t("switcher.choose_project")}
              </span>
              <ChevronsUpDown aria-hidden />
            </MenuTrigger>
            <MenuPopup align="start" className="max-w-80">
              <MenuRadioGroup
                value={project?.slug ?? ""}
                onValueChange={(slug: string) => {
                  const p = org.projects.find((x) => x.slug === slug);
                  const e = p && defaultEnv(org, p);
                  go(e ? `/${org.slug}/${slug}/${e.slug}` : `/${org.slug}/${slug}`);
                }}
              >
                <MenuGroupLabel>{t("switcher.projects")}</MenuGroupLabel>
                {org.projects.map((p) => (
                  <MenuRadioItem key={p.id} value={p.slug}>
                    {p.name}
                  </MenuRadioItem>
                ))}
              </MenuRadioGroup>
              <MenuSeparator />
              <MenuGroup>
                <MenuItem onClick={() => go(`/${org.slug}`)}>{t("switcher.all_projects")}</MenuItem>
              </MenuGroup>
            </MenuPopup>
          </Menu>
        </>
      )}
      {org && project && (
        <>
          <span aria-hidden className="text-muted-foreground">
            /
          </span>
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="ghost"
                  size="sm"
                  className="min-w-0"
                  aria-label={t("switcher.env", { name: env?.name ?? "" })}
                />
              }
            >
              <span aria-hidden className="size-2 rounded-full bg-(--env-accent)" />
              <span className="max-w-40 truncate">{env?.name ?? t("switcher.choose_env")}</span>
              <ChevronsUpDown aria-hidden />
            </MenuTrigger>
            <MenuPopup align="start" className="max-w-80">
              <MenuRadioGroup
                value={env?.slug ?? ""}
                onValueChange={(slug: string) => {
                  const path = env
                    ? switchEnvPath(pathname, slug)
                    : `/${org.slug}/${project.slug}/${slug}`;
                  broadcast({ type: "env", path });
                  go(path);
                }}
              >
                <MenuGroupLabel>{t("switcher.envs")}</MenuGroupLabel>
                {project.environments.map((e) => (
                  <MenuRadioItem key={e.id} value={e.slug}>
                    {e.name}
                    <span className="ms-2 text-muted-foreground text-xs">{t(`env.${e.kind}`)}</span>
                  </MenuRadioItem>
                ))}
              </MenuRadioGroup>
            </MenuPopup>
          </Menu>
        </>
      )}
    </nav>
  );
}
