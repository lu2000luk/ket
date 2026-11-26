// Org / project switcher and env pill at the top of the sidebar (08 §1 [added], §2.5, DESIGN.md "Sidebar"). One
// trigger (org tile, project name, org name, chevron) opens a searchable list of every org's projects; the
// environment is a small colored pill (production red, staging amber) whose switch keeps project-level sub-paths.
// In the rail only the org tile and the env dot show.
import { Popover as PopoverPrimitive } from "@base-ui/react/popover";
import { useLocation, useNavigate } from "@tanstack/react-router";
import { Check, ChevronsUpDown } from "lucide-react";
import { useState } from "react";
import { EntityAvatar } from "@/components/ui/avatar";
import {
  Command,
  CommandCollection,
  CommandEmpty,
  CommandGroup,
  CommandGroupLabel,
  CommandInput,
  CommandItem,
  CommandList,
} from "@/components/ui/command";
import {
  Menu,
  MenuGroupLabel,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuTrigger,
} from "@/components/ui/menu";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { initialsOf } from "@/lib/identicon";
import { defaultEnv, switchEnvPath } from "@/lib/paths";
import { broadcast } from "@/lib/session";
import { cn, popupMotion } from "@/lib/utils";
import type { Scope } from "./app-shell";

/** The org's generated glass icon (a 6px-radius square; DESIGN.md "Avatars and entity icons"). */
function OrgTile({ name }: { name: string }) {
  return <EntityAvatar seed={name} label={initialsOf(name, 1)} size={24} shape="square" />;
}

interface Choice {
  id: string;
  label: string;
  org: string;
  href: string;
  current: boolean;
}

interface ChoiceGroup {
  value: string;
  items: Choice[];
}

export function ScopeSwitcher({ scope, rail = false }: { scope: Scope; rail?: boolean }) {
  const navigate = useNavigate();
  const [open, setOpen] = useState(false);
  const { me, org, project } = scope;
  const title = project?.name ?? org?.name ?? "Ket";

  const groups: ChoiceGroup[] = me.orgs.map((o) => ({
    value: o.name,
    items: [
      ...o.projects.map((p) => {
        const e = defaultEnv(o, p);
        return {
          id: p.id,
          label: p.name,
          org: o.name,
          href: e ? `/${o.slug}/${p.slug}/${e.slug}` : `/${o.slug}/${p.slug}`,
          current: o.id === org?.id && p.id === project?.id,
        };
      }),
      {
        id: `${o.id}:all`,
        label: t("switcher.all_projects"),
        org: o.name,
        href: `/${o.slug}`,
        current: o.id === org?.id && !project,
      },
    ],
  }));

  const trigger = (
    <PopoverPrimitive.Trigger
      className={cn(
        "flex h-10 min-w-0 flex-1 items-center gap-2 rounded-lg ps-[7px] pe-1.5 text-start outline-none hover:bg-sidebar-accent/70 focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent/70",
        rail && "size-10 flex-none justify-center px-0",
      )}
      aria-label={t("switcher.project", { name: title })}
    >
      <OrgTile name={org?.name ?? "Ket"} />
      {!rail && (
        <>
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="truncate font-medium text-foreground leading-5">{title}</span>
            {project && org && (
              <span className="truncate text-meta text-muted-foreground">{org.name}</span>
            )}
          </span>
          <ChevronsUpDown aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
        </>
      )}
    </PopoverPrimitive.Trigger>
  );
  return (
    <PopoverPrimitive.Root open={open} onOpenChange={setOpen}>
      {rail ? (
        <Tip label={title} side="right" sideOffset={8}>
          {trigger}
        </Tip>
      ) : (
        trigger
      )}
      <PopoverPrimitive.Portal>
        <PopoverPrimitive.Positioner
          className="z-50"
          side={rail ? "right" : "bottom"}
          align="start"
          sideOffset={4}
        >
          <PopoverPrimitive.Popup
            aria-label={t("switcher.label")}
            className={cn(
              popupMotion,
              "flex w-72 flex-col overflow-hidden rounded-xl border border-popover-border bg-popover text-popover-foreground outline-none",
            )}
          >
            <Command
              items={groups}
              itemToStringValue={(i) => `${(i as Choice).label} ${(i as Choice).org}`}
            >
              <CommandInput
                placeholder={t("switcher.search")}
                aria-label={t("switcher.search")}
                size="default"
              />
              <div className="max-h-80 overflow-y-auto border-t">
                <CommandEmpty>{t("switcher.empty")}</CommandEmpty>
                <CommandList className="not-empty:p-1">
                  {(group: ChoiceGroup) => (
                    <CommandGroup key={group.value} items={group.items}>
                      <CommandGroupLabel>{group.value}</CommandGroupLabel>
                      <CommandCollection>
                        {(item: Choice) => (
                          <CommandItem
                            key={item.id}
                            value={item}
                            onClick={() => {
                              setOpen(false);
                              void navigate({ href: item.href });
                            }}
                          >
                            <EntityAvatar
                              seed={item.id.endsWith(":all") ? item.org : item.label}
                              label={initialsOf(
                                item.id.endsWith(":all") ? item.org : item.label,
                                1,
                              )}
                              size={16}
                              shape="square"
                            />
                            <span
                              className={cn(
                                "min-w-0 flex-1 truncate",
                                item.id.endsWith(":all") && "text-muted-foreground",
                              )}
                            >
                              {item.label}
                            </span>
                            {item.current && <Check aria-hidden className="size-4 shrink-0" />}
                          </CommandItem>
                        )}
                      </CommandCollection>
                    </CommandGroup>
                  )}
                </CommandList>
              </div>
            </Command>
          </PopoverPrimitive.Popup>
        </PopoverPrimitive.Positioner>
      </PopoverPrimitive.Portal>
    </PopoverPrimitive.Root>
  );
}

/** The environment as a small colored pill; its menu switches env and keeps the project-level sub-path. */
export function EnvPill({ scope, rail = false }: { scope: Scope; rail?: boolean }) {
  const navigate = useNavigate();
  const { pathname } = useLocation();
  const { org, project, env } = scope;
  if (!org || !project) return null;
  const trigger = (
    <MenuTrigger
      className={cn(
        "flex h-6 min-w-0 items-center gap-1.5 rounded-full border border-sidebar-border bg-background/60 px-2 font-medium text-micro outline-none hover:bg-sidebar-accent focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent",
        rail ? "mx-auto size-7 justify-center px-0" : "max-w-full",
      )}
      aria-label={t("switcher.env", { name: env?.name ?? "" })}
    >
      <span aria-hidden className="size-2 shrink-0 rounded-full bg-(--env-accent)" />
      {!rail && (
        <>
          <span className="truncate">{env?.name ?? t("switcher.choose_env")}</span>
          {/* the kind only when the name does not already say it ("Production production") */}
          {env && env.name.toLowerCase() !== env.kind && (
            <span className="truncate font-normal text-muted-foreground">
              {t(`env.${env.kind}`)}
            </span>
          )}
          <ChevronsUpDown aria-hidden className="size-3 shrink-0 text-muted-foreground" />
        </>
      )}
    </MenuTrigger>
  );
  return (
    <Menu>
      {rail ? (
        <Tip label={t("switcher.env", { name: env?.name ?? "" })} side="right" sideOffset={8}>
          {trigger}
        </Tip>
      ) : (
        trigger
      )}
      <MenuPopup align="start" side={rail ? "right" : "bottom"} className="max-w-80">
        <MenuRadioGroup
          value={env?.slug ?? ""}
          onValueChange={(slug: string) => {
            const path = env
              ? switchEnvPath(pathname, slug)
              : `/${org.slug}/${project.slug}/${slug}`;
            broadcast({ type: "env", path });
            void navigate({ href: path });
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
  );
}
