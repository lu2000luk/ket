// Command palette (Mod+K, 08 §1, §2.5): navigation, entity search over the list Ops, and Op actions ("turn off flag
// X in staging", any Op through the runner). Entities load only while it is open and only where the member may read.
import { useQueries } from "@tanstack/react-query";
import { useNavigate } from "@tanstack/react-router";
import { type ReactNode, useMemo, useState } from "react";
import { EntityIcon, type EntityKind, iconOf } from "@/components/icons/entity-icon";
import {
  Command,
  CommandCollection,
  CommandDialog,
  CommandDialogPopup,
  CommandEmpty,
  CommandGroup,
  CommandGroupLabel,
  CommandInput,
  CommandItem,
  CommandList,
  CommandPanel,
  CommandShortcut,
} from "@/components/ui/command";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { shortcutText } from "@/lib/actions";
import { type OpName, opQuery, useApi, useOpMutation } from "@/lib/api";
import { OPS } from "@/lib/api/ops.gen";
import { t } from "@/lib/i18n";
import { NAV_ITEMS } from "@/lib/nav";
import { usePageActionList } from "@/lib/page-actions";
import { bareRay, idKind, isRay, normalizeId } from "@/lib/requests";
import { SCRATCH_PERMISSION } from "@/lib/scratchpad";
import { can, envSwitch, type MeEnv } from "@/lib/session";
import { setTheme } from "@/lib/theme";
import { toast } from "@/lib/toast";
import { envBase, type Scope } from "./app-shell";

export interface PaletteItem {
  id: string;
  label: string;
  hint?: string;
  keywords?: string;
  /** an entity's icon (owner item 3n) */
  icon?: ReactNode;
  run: () => void;
}
interface PaletteGroup {
  value: string;
  items: PaletteItem[];
}

interface FlagRow {
  key: string;
  name?: string | null;
  enabled: boolean;
  icon?: unknown;
}
interface Named {
  id: string;
  name: string;
  slug?: string;
  key?: string;
  icon?: unknown;
}

const entityIcon = (icon: unknown, kind: EntityKind) => (
  <EntityIcon icon={iconOf(icon)} kind={kind} size={16} />
);

const ENTITY_LIMIT = 100;
const ENTITY_OF: Partial<Record<string, EntityKind>> = {
  insights: "insight",
  dashboards: "dashboard",
  experiments: "experiment",
};

export function CommandPalette({
  open,
  onOpenChange,
  scope,
  onRunOp,
  run,
  onScratchpad,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  scope: Scope;
  onRunOp: (name?: string) => void;
  /** runs an action of the registry (lib/actions.ts): the same actions, and shortcuts, as the keys and menus */
  run: (id: string) => boolean;
  /** opens the scratchpad overlay (08 §13) with the current page's entity as context */
  onScratchpad?: () => void;
}) {
  const api = useApi();
  const navigate = useNavigate();
  const [q, setQ] = useState("");
  const [confirm, setConfirm] = useState<{ flag: FlagRow; env: MeEnv } | null>(null);
  const toggle = useOpMutation("flags.toggle");
  const { me, project, env } = scope;
  const base = envBase(scope);
  const go = (href: string) => void navigate({ href });
  const close = () => onOpenChange(false);

  const sources = useMemo(() => {
    if (!project || !env) return [];
    const p = { project_id: project.id };
    const e = { env_id: env.id };
    return [
      {
        op: "flags.list",
        input: { ...e, limit: ENTITY_LIMIT },
        perm: "flags:read",
        field: "flags",
      },
      {
        op: "scripts.list",
        input: { ...p, limit: ENTITY_LIMIT },
        perm: "scripts:read",
        field: "scripts",
      },
      { op: "insights.list", input: p, perm: "insights:read", field: "insights" },
      {
        op: "dashboards.list",
        input: { ...p, limit: ENTITY_LIMIT },
        perm: "insights:read",
        field: "dashboards",
      },
      {
        op: "experiments.list",
        input: { ...e, limit: ENTITY_LIMIT },
        perm: "experiments:read",
        field: "experiments",
      },
      {
        op: "cohorts.list",
        input: { ...p, limit: ENTITY_LIMIT },
        perm: "cohorts:read",
        field: "cohorts",
      },
      {
        op: "events.list_definitions",
        input: { ...p, limit: ENTITY_LIMIT },
        perm: "events:read",
        field: "definitions",
      },
    ] as const satisfies readonly { op: OpName; input: object; perm: string; field: string }[];
  }, [project, env]);

  const results = useQueries({
    queries: sources.map((s) => ({
      ...opQuery<Record<string, unknown[]>>(api, s.op, s.input),
      enabled: open && can(project, s.perm),
    })),
  });

  const runToggle = (flag: FlagRow, e: MeEnv) =>
    toggle.mutate(
      { env_id: e.id, key: flag.key, enabled: !flag.enabled },
      {
        onSuccess: () =>
          toast.success(
            t(flag.enabled ? "palette.flag_off_done" : "palette.flag_on_done", {
              key: flag.key,
              env: e.name,
            }),
          ),
        onError: (err) => toast.error(err),
      },
    );

  // what the open page lends (the query builder's actions), listed first
  const page = usePageActionList();
  // biome-ignore lint/correctness/useExhaustiveDependencies: the callbacks only close over values listed here
  const groups: PaletteGroup[] = useMemo(() => {
    const nav: PaletteItem[] = [];
    if (base) {
      nav.push({
        id: "nav:home",
        label: t("nav.overview"),
        hint: shortcutText("go:/"),
        run: () => go(base),
      });
      for (const i of NAV_ITEMS)
        if (can(project, i.perm))
          nav.push({
            id: `nav:${i.to}`,
            label: t(i.label),
            hint: shortcutText(`go:${i.to}`),
            run: () => go(base + i.to),
          });
    }
    nav.push(
      { id: "nav:profile", label: t("account.profile"), run: () => go("/account/profile") },
      { id: "nav:security", label: t("account.security"), run: () => go("/account/security") },
      {
        id: "nav:appearance",
        label: t("account.appearance"),
        run: () => go("/account/appearance"),
      },
    );

    const switchTo: PaletteItem[] = [];
    for (const o of me.orgs)
      for (const p of o.projects)
        for (const e of p.environments)
          if (e.id !== env?.id)
            switchTo.push({
              id: `env:${e.id}`,
              label: `${o.name} / ${p.name} / ${e.name}`,
              keywords: `${o.slug} ${p.slug} ${e.slug} ${e.kind}`,
              run: () => go(`/${o.slug}/${p.slug}/${e.slug}`),
            });

    const entities: PaletteItem[] = [];
    const actions: PaletteItem[] = [];
    if (base && env)
      sources.forEach((s, n) => {
        const rows = (results[n]?.data?.[s.field] ?? []) as unknown[];
        for (const row of rows) {
          if (s.op === "flags.list") {
            const f = row as FlagRow;
            entities.push({
              id: `flag:${f.key}`,
              label: t("palette.flag", { name: f.name || f.key }),
              keywords: f.key,
              icon: entityIcon(f.icon, "flag"),
              run: () => go(`${base}/flags/${encodeURIComponent(f.key)}`),
            });
            if (can(project, "flags:write"))
              actions.push({
                id: `toggle:${f.key}`,
                label: t(f.enabled ? "palette.flag_off" : "palette.flag_on", {
                  key: f.key,
                  env: env.name,
                }),
                keywords: "toggle flag kill switch",
                run: () =>
                  envSwitch(env, "confirm_changes")
                    ? setConfirm({ flag: f, env })
                    : runToggle(f, env),
              });
          } else if (s.op === "events.list_definitions") {
            const d = row as { name: string; icon?: unknown };
            entities.push({
              id: `event:${d.name}`,
              label: t("palette.event", { name: d.name }),
              icon: entityIcon(d.icon, "event"),
              run: () => go(`${base}/events/definitions/${encodeURIComponent(d.name)}`),
            });
          } else {
            const r = row as Named;
            const kind = s.op.split(".")[0] as
              | "scripts"
              | "insights"
              | "cohorts"
              | "dashboards"
              | "experiments";
            const entity = ENTITY_OF[kind];
            entities.push({
              id: `${kind}:${r.id}`,
              label: t(`palette.${kind}`, { name: r.name }),
              keywords: r.slug ?? r.key,
              icon: entity ? entityIcon(r.icon, entity) : undefined,
              run: () => go(`${base}/${kind}/${encodeURIComponent(r.id)}`),
            });
          }
        }
      });

    if (onScratchpad && env && can(project, SCRATCH_PERMISSION))
      actions.push({
        id: "act:scratchpad",
        label: t("palette.scratchpad"),
        keywords: "scratch run script console js ts",
        run: onScratchpad,
      });
    actions.push(
      { id: "act:op", label: t("palette.run_op"), keywords: "op api call", run: () => onRunOp() },
      {
        id: "act:shortcuts",
        label: t("shortcuts.title"),
        hint: shortcutText("shortcuts"),
        run: () => run("shortcuts"),
      },
      {
        id: "act:sidebar",
        label: t("shell.toggle_sidebar"),
        keywords: "sidebar rail collapse expand",
        hint: shortcutText("sidebar"),
        run: () => run("sidebar"),
      },
      {
        id: "act:light",
        label: t("palette.theme", { theme: t("appearance.light") }),
        run: () => setTheme("light"),
      },
      {
        id: "act:dark",
        label: t("palette.theme", { theme: t("appearance.dark") }),
        run: () => setTheme("dark"),
      },
      {
        id: "act:system",
        label: t("palette.theme", { theme: t("appearance.system") }),
        run: () => setTheme("system"),
      },
      { id: "act:logout", label: t("user.logout"), run: () => go("/logout") },
    );

    // a pasted request, trace or Cloudflare ray id opens its request; a Worker's log lines name the ray
    const id = q.trim();
    const ids: PaletteItem[] = [];
    if (
      base &&
      can(project, "analytics:read") &&
      (isRay(id) || /request|trace/.test(idKind(id) ?? ""))
    ) {
      ids.push({
        id: "id:request",
        label: t("palette.request_id", { id }),
        run: () => go(`${base}/requests/${encodeURIComponent(normalizeId(id))}`),
      });
      if (isRay(id))
        ids.push({
          id: "id:logs",
          label: t("palette.ray_logs", { id }),
          run: () => go(`${base}/logs?q=${bareRay(id)}`),
        });
    }

    const out: PaletteGroup[] = [
      { value: t("palette.request"), items: ids },
      { value: t("palette.page"), items: page },
      { value: t("palette.navigation"), items: nav },
      { value: t("palette.entities"), items: entities },
      { value: t("palette.actions"), items: actions },
      { value: t("palette.switch"), items: switchTo },
    ];
    // every Op by name, only once the member types (255 rows would drown the idle list)
    if (q.trim())
      out.push({
        value: t("palette.ops"),
        items: Object.entries(OPS).map(([name, [, , summary]]) => ({
          id: `op:${name}`,
          label: name,
          keywords: summary,
          hint: summary,
          run: () => onRunOp(name),
        })),
      });
    return out.filter((g) => g.items.length > 0);
  }, [base, env, me, project, q, results, sources, run, page]);

  return (
    <>
      <CommandDialog open={open} onOpenChange={onOpenChange}>
        {/* opened by ⌘K many times a day: no enter/exit motion (keyboard-initiated) */}
        <CommandDialogPopup
          aria-label={t("palette.title")}
          className="transition-none"
          backdropClassName="transition-none"
        >
          <Command
            items={groups}
            value={q}
            onValueChange={setQ}
            itemToStringValue={(i) =>
              `${(i as PaletteItem).label} ${(i as PaletteItem).keywords ?? ""}`
            }
          >
            <CommandInput
              placeholder={t("palette.placeholder")}
              aria-label={t("palette.placeholder")}
            />
            <CommandPanel>
              <CommandEmpty>{t("palette.empty")}</CommandEmpty>
              <CommandList>
                {(group: PaletteGroup) => (
                  <CommandGroup key={group.value} items={group.items}>
                    <CommandGroupLabel>{group.value}</CommandGroupLabel>
                    <CommandCollection>
                      {(item: PaletteItem) => (
                        <CommandItem
                          key={item.id}
                          value={item}
                          onClick={() => {
                            close();
                            item.run();
                          }}
                        >
                          {item.icon}
                          <span className="truncate">{item.label}</span>
                          {item.hint && (
                            <CommandShortcut className="max-w-64 truncate">
                              {item.hint}
                            </CommandShortcut>
                          )}
                        </CommandItem>
                      )}
                    </CommandCollection>
                  </CommandGroup>
                )}
              </CommandList>
            </CommandPanel>
          </Command>
        </CommandDialogPopup>
      </CommandDialog>
      <ConfirmDialog
        open={!!confirm}
        onOpenChange={(o) => !o && setConfirm(null)}
        title={
          confirm
            ? t(confirm.flag.enabled ? "palette.flag_off" : "palette.flag_on", {
                key: confirm.flag.key,
                env: confirm.env.name,
              })
            : ""
        }
        description={t("palette.production_confirm")}
        confirmLabel={t(confirm?.flag.enabled ? "palette.turn_off" : "palette.turn_on")}
        onConfirm={() => confirm && runToggle(confirm.flag, confirm.env)}
      />
    </>
  );
}
