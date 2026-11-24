// Org / project / environment switcher at the top of the sidebar (08 §1 [added], §2.5, DESIGN.md "Shell"): the org
// and project as menus, the environment as a colored pill (production red, staging amber). The env switch keeps
// project-level sub-paths. In the collapsed rail the org tile, the project initial and the env dot show.
import { useLocation, useNavigate } from "@tanstack/react-router";
import { ChevronsUpDown } from "lucide-react";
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
import { cn } from "@/lib/utils";
import type { Scope } from "./app-shell";

const trigger =
  "flex h-8 w-full min-w-0 items-center gap-2 rounded-md px-2 text-start outline-none hover:bg-sidebar-accent focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent";

/** The org's initial on a neutral tile (monochrome, DESIGN.md "Icons"). */
function OrgTile({ name }: { name: string }) {
  return (
    <span
      aria-hidden
      className="flex size-5 shrink-0 items-center justify-center rounded-sm bg-gray-800 font-semibold text-[10px] text-gray-100"
    >
      {(name.trim()[0] ?? "?").toUpperCase()}
    </span>
  );
}

export function EnvSwitcher({ scope, rail = false }: { scope: Scope; rail?: boolean }) {
  const navigate = useNavigate();
  const { pathname } = useLocation();
  const { me, org, project, env } = scope;
  const go = (href: string) => void navigate({ href });

  return (
    <nav aria-label={t("switcher.label")} className="flex min-w-0 flex-col gap-0.5">
      <Menu>
        <MenuTrigger
          className={cn(trigger, "text-foreground", rail && "justify-center px-0")}
          aria-label={t("switcher.org", { name: org?.name ?? "" })}
          title={rail ? org?.name : undefined}
        >
          <OrgTile name={org?.name ?? "Ket"} />
          {!rail && (
            <>
              <span className="min-w-0 flex-1 truncate font-medium">
                {org?.name ?? t("switcher.choose_org")}
              </span>
              <ChevronsUpDown aria-hidden className="size-3.5 shrink-0 opacity-60" />
            </>
          )}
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
        <Menu>
          <MenuTrigger
            className={cn(trigger, "text-sidebar-foreground", rail && "justify-center px-0")}
            aria-label={t("switcher.project", { name: project?.name ?? "" })}
            title={rail ? (project?.name ?? t("switcher.choose_project")) : undefined}
          >
            {rail ? (
              <span aria-hidden className="font-medium text-meta">
                {(project?.name.trim()[0] ?? "·").toUpperCase()}
              </span>
            ) : (
              <>
                <span className="min-w-0 flex-1 truncate">
                  {project?.name ?? t("switcher.choose_project")}
                </span>
                <ChevronsUpDown aria-hidden className="size-3.5 shrink-0 opacity-60" />
              </>
            )}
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
      )}
      {org && project && (
        <Menu>
          <MenuTrigger
            className={cn(
              "mt-1 flex h-7 min-w-0 items-center gap-1.5 rounded-full border bg-background px-2.5 font-medium text-meta outline-none hover:bg-sidebar-accent focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent",
              rail ? "mx-auto size-7 justify-center px-0" : "self-start",
            )}
            aria-label={t("switcher.env", { name: env?.name ?? "" })}
            title={rail ? env?.name : undefined}
          >
            <span aria-hidden className="size-2 shrink-0 rounded-full bg-(--env-accent)" />
            {!rail && (
              <>
                <span className="max-w-36 truncate">{env?.name ?? t("switcher.choose_env")}</span>
                {/* the kind only when the name does not already say it ("Production production") */}
                {env && env.name.toLowerCase() !== env.kind && (
                  <span className="text-muted-foreground">{t(`env.${env.kind}`)}</span>
                )}
                <ChevronsUpDown aria-hidden className="size-3 shrink-0 opacity-60" />
              </>
            )}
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
                  <span className="flex items-center gap-2" data-env-kind={e.kind}>
                    <span aria-hidden className="size-2 rounded-full bg-(--env-accent)" />
                    {e.name}
                    <span className="text-muted-foreground text-xs">{t(`env.${e.kind}`)}</span>
                  </span>
                </MenuRadioItem>
              ))}
            </MenuRadioGroup>
          </MenuPopup>
        </Menu>
      )}
    </nav>
  );
}
