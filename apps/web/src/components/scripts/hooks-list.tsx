// The hooks page's "Hooks list" tab: every hook point of the catalog (sync and `.background`) plus the keyed hook
// ids the project's live deployments register (events.trigger:signup, jobs.run:<name>, http.route paths), grouped
// by area, with URL-synced filters and a drawer per row (facts, TS signature, example, "New script for this hook").

import { useNavigate } from "@tanstack/react-router";
import { Plus, Search } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { FilterBar, type FilterDef, ToggleChip, useUrlFilter } from "@/components/filter-bar";
import { Section } from "@/components/page";
import { EnvLink, useBase, useScope } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type HookFamily, hookExample, hookSignature, type Out, type Script } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Registration = NonNullable<Out<"scripts.hooks_catalog">["registered"]>[number];

export interface HookRow {
  /** the hook id, or the pattern of a keyed family (`events.trigger:<key>`) */
  id: string;
  family: HookFamily;
  background: boolean;
  /** null: the catalog's own row; set: an instance a script registers */
  key: string | null;
  /** the registering script of an instance row */
  script?: { id: string; slug: string; name: string; version?: number };
  /** the live registrations this row covers, in every env */
  regs: Registration[];
}

/**
 * The rows of the tab: per family its sync and `.background` rows, then one row per (keyed hook id, script) that
 * live deployments register; ordered by area (first appearance in the catalog), the catalog order inside.
 */
export function hookRows(
  hooks: HookFamily[],
  registered: Registration[],
  envId?: string,
): HookRow[] {
  const rows: HookRow[] = [];
  for (const f of hooks) {
    for (const background of f.background_id ? [false, true] : [false]) {
      const variant = background ? "background" : "sync";
      const own = registered.filter((r) => r.family === f.id && r.variant === variant);
      const base = (background ? f.background_id : f.id) ?? "";
      rows.push({
        id: f.keyed ? `${base}:<key>` : base,
        family: f,
        background,
        key: null,
        regs: own,
      });
      const instances = new Map<string, Registration[]>();
      for (const r of own) {
        if (r.key == null) continue;
        const k = `${r.hook}\n${r.script_id}`;
        instances.set(k, [...(instances.get(k) ?? []), r]);
      }
      for (const regs of instances.values()) {
        const r = regs.find((x) => x.env_id === envId && x.track === "stable") ?? regs[0];
        if (!r) continue;
        rows.push({
          id: r.hook ?? "",
          family: f,
          background,
          key: r.key ?? null,
          script: {
            id: r.script_id ?? "",
            slug: r.script ?? "",
            name: r.script_name ?? r.script ?? "",
            version: r.version,
          },
          regs,
        });
      }
    }
  }
  const areas = [...new Set(hooks.map((h) => h.area ?? ""))];
  return rows
    .map((r, i) => ({ r, i }))
    .sort(
      (a, b) =>
        areas.indexOf(a.r.family.area ?? "") - areas.indexOf(b.r.family.area ?? "") || a.i - b.i,
    )
    .map(({ r }) => r);
}

/** Scripts with a live stable handler of the row in `envId`. */
export const handlersIn = (row: HookRow, envId: string) =>
  new Set(
    row.regs.filter((r) => r.env_id === envId && r.track === "stable").map((r) => r.script_id),
  ).size;

const ms = (n?: number | null) =>
  n == null
    ? "—"
    : n >= 60_000 && n % 60_000 === 0
      ? `${n / 60_000} min`
      : n >= 1000 && n % 1000 === 0
        ? `${n / 1000} s`
        : `${n} ms`;

/** The timeouts, fail mode and effects of the row's variant. */
function variantOf(row: HookRow) {
  const f = row.family;
  const bg = row.background ? f.background : null;
  return bg
    ? {
        timeout: `${ms(bg.default_timeout_ms)} / ${ms(bg.max_timeout_ms)}`,
        durable:
          bg.durable_default_timeout_ms != null
            ? `${ms(bg.durable_default_timeout_ms)} / ${ms(bg.durable_max_timeout_ms)}`
            : null,
        failMode: bg.fail_mode ?? "log",
        effects: bg.effects ?? [],
      }
    : {
        timeout: `${ms(f.default_timeout_ms)} / ${ms(f.max_timeout_ms)}`,
        durable: null,
        failMode: f.fail_mode ?? "",
        effects: f.effects ?? [],
      };
}

export function HooksList() {
  const { project, env } = useScope();
  const [q, setQ] = useUrlFilter("q");
  const [source] = useUrlFilter("source");
  const [type] = useUrlFilter("type");
  const [area] = useUrlFilter("area");
  const [here, setHere] = useUrlFilter("here");
  const [open, setOpen] = useState<string | null>(null);
  const data = useOpQuery<Out<"scripts.hooks_catalog">>(
    "scripts.hooks_catalog",
    { project_id: project.id, registered: true },
    { staleTime: 60_000 },
  );
  const all = data.data && hookRows(data.data.hooks, data.data.registered ?? [], env.id);
  const needle = (q ?? "").trim().toLowerCase();
  const rows = all?.filter(
    (r) =>
      (!source || (source === "script") === !!r.script) &&
      (!type || (type === "background") === r.background) &&
      (!area || r.family.area === area) &&
      (!here || handlersIn(r, env.id) > 0) &&
      (!needle ||
        r.id.toLowerCase().includes(needle) ||
        (r.family.api ?? "").toLowerCase().includes(needle) ||
        (r.family.fires ?? "").toLowerCase().includes(needle) ||
        (r.script?.name ?? "").toLowerCase().includes(needle)),
  );
  const envName = (id?: string) => project.environments.find((e) => e.id === id)?.name ?? id ?? "";

  const filters: FilterDef[] = [
    {
      key: "source",
      label: t("hooks.source"),
      options: [
        { value: "builtin", label: t("hooks.builtin") },
        { value: "script", label: t("hooks.from_scripts") },
      ],
    },
    {
      key: "type",
      label: t("hooks.type"),
      options: [
        { value: "sync", label: t("hooks.type_sync") },
        { value: "background", label: t("hooks.type_background") },
      ],
    },
    {
      key: "area",
      label: t("hooks.area"),
      options: [...new Set((data.data?.hooks ?? []).map((h) => h.area ?? ""))].map((a) => ({
        value: a,
        label: a,
      })),
    },
  ];

  const columns: Column<HookRow>[] = [
    {
      id: "hook",
      header: t("hooks.hook"),
      title: (r) => r.id,
      cell: (r) => <CopyValue value={r.id} />,
    },
    {
      id: "type",
      header: t("hooks.type"),
      className: "w-24",
      cell: (r) => t(r.background ? "hooks.type_background" : "hooks.type_sync"),
    },
    {
      id: "timeout",
      header: t("hooks.timeout"),
      className: "w-28",
      cell: (r) => <span className="tabular-nums">{variantOf(r).timeout}</span>,
    },
    {
      id: "fail",
      header: t("hooks.on_error"),
      className: "w-20",
      cell: (r) => variantOf(r).failMode,
    },
    {
      id: "source",
      header: t("hooks.source"),
      className: "w-44 max-w-44",
      title: (r) => (r.script ? r.script.name : undefined),
      cell: (r) =>
        r.script ? (
          <EnvLink to={`/scripts/${r.script.slug}`}>
            <Truncate>
              {t("hooks.script_version", { name: r.script.name, v: r.script.version ?? "" })}
            </Truncate>
          </EnvLink>
        ) : (
          <span className="text-muted-foreground">{t("hooks.builtin")}</span>
        ),
    },
    {
      id: "envs",
      header: t("hooks.live_in"),
      className: "w-36 max-w-36",
      cell: (r) => {
        const envs = [...new Set(r.regs.map((x) => x.env_id))].map(envName);
        return envs.length === 0 ? (
          <span className="text-muted-foreground">—</span>
        ) : (
          <Truncate>{envs.join(", ")}</Truncate>
        );
      },
    },
    {
      id: "handlers",
      header: t("hooks.here"),
      numeric: true,
      className: "w-28",
      cell: (r) => handlersIn(r, env.id) || <span className="text-muted-foreground">—</span>,
    },
  ];

  if (data.isError)
    return <QueryError error={data.error} retry={() => data.refetch()} className="" />;

  const at = rows?.findIndex((r) => rowKey(r) === open) ?? -1;
  const current = at >= 0 ? rows?.[at] : undefined;

  return (
    <>
      <DataGrid
        id="hooks-list"
        label={t("hooks.list")}
        columns={columns}
        rows={rows}
        loading={!data.data}
        rowKey={rowKey}
        group={(r) => r.family.area ?? ""}
        onOpen={(r) => setOpen(rowKey(r))}
        rowActions={(r) => [copyAction("copy-name", t("menu.copy_name"), r.id)]}
        toolbar={
          <FilterBar filters={filters}>
            <div className="relative order-first w-full sm:w-64">
              <Search
                aria-hidden
                className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
              />
              <Input
                size="sm"
                type="search"
                aria-label={t("hooks.search")}
                className="ps-7"
                value={q ?? ""}
                maxLength={200}
                onChange={(e) => setQ(e.target.value || undefined)}
                placeholder={t("hooks.search")}
              />
            </div>
            <ToggleChip pressed={!!here} onPressedChange={(v) => setHere(v ? "1" : undefined)}>
              {t("hooks.has_handlers_here")}
            </ToggleChip>
          </FilterBar>
        }
        empty={<EmptyState variant="no-results" level={2} title={t("hooks.no_match")} />}
      />
      <Sheet open={!!current} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup size="lg">
          {current && (
            <HookDetail
              row={current}
              envName={envName}
              writable={can(project, "scripts:write")}
              onPrev={at > 0 ? () => setOpen(rowKey(rows?.[at - 1] as HookRow)) : undefined}
              onNext={
                rows && at < rows.length - 1
                  ? () => setOpen(rowKey(rows[at + 1] as HookRow))
                  : undefined
              }
            />
          )}
        </SheetPopup>
      </Sheet>
    </>
  );
}

const rowKey = (r: HookRow) => `${r.id}\n${r.script?.id ?? ""}`;

function HookDetail({
  row,
  envName,
  writable,
  onPrev,
  onNext,
}: {
  row: HookRow;
  envName: (id?: string) => string;
  writable: boolean;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const [creating, setCreating] = useState(false);
  const f = row.family;
  const v = variantOf(row);
  const facts: [string, string][] = [
    [t("hooks.area"), f.area ?? ""],
    [t("hooks.type"), t(row.background ? "hooks.type_background" : "hooks.type_sync")],
    [t("hooks.timeout"), v.timeout],
    ...(v.durable ? [[t("hooks.durable_timeout"), v.durable] as [string, string]] : []),
    [t("hooks.on_error"), v.failMode],
    [t("hooks.fanout"), row.background ? "independent" : (f.fanout ?? "")],
    [t("hooks.max_handlers"), String(f.max_handlers ?? "")],
    [t("hooks.request_path"), t(f.request_path && !row.background ? "elixir.yes" : "elixir.no")],
    [t("hooks.cacheable"), t(f.cacheable && !row.background ? "elixir.yes" : "elixir.no")],
    [t("hooks.ctx_type"), f.ctx_type ?? ""],
    [t("hooks.result_type"), (!row.background && f.result_type) || "void"],
  ];
  // the catalog row of a keyed family has no key: the template uses the argument names
  const hookId = row.key != null ? row.id : ((row.background ? f.background_id : f.id) ?? "");
  const byEnv = new Map<string, Registration[]>();
  for (const r of row.regs) byEnv.set(r.env_id ?? "", [...(byEnv.get(r.env_id ?? "") ?? []), r]);

  return (
    <>
      <SheetHeader onPrev={onPrev} onNext={onNext}>
        <SheetTitle className="truncate font-mono">{row.id}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {f.fires && <p className="text-body">{f.fires}</p>}
        <dl className="grid grid-cols-2 gap-x-4 gap-y-3 sm:grid-cols-3">
          {facts.map(([k, val]) => (
            <div key={k} className="flex min-w-0 flex-col gap-0.5">
              <dt className="text-meta text-muted-foreground">{k}</dt>
              <dd className="truncate" title={val}>
                {val}
              </dd>
            </div>
          ))}
        </dl>
        <Section title={t("hooks.effects")}>
          {v.effects.length === 0 ? (
            <p className="text-body text-muted-foreground">—</p>
          ) : (
            <ul className="flex flex-wrap gap-1.5">
              {v.effects.map((e) => (
                <li key={e} className="rounded-sm bg-muted px-1.5 font-mono text-mono">
                  {e}
                </li>
              ))}
            </ul>
          )}
        </Section>
        {byEnv.size > 0 && (
          <Section title={t("hooks.live_in")}>
            <ul className="flex flex-col gap-1 text-body">
              {[...byEnv].map(([envId, regs]) => (
                <li key={envId} className="flex min-w-0 flex-wrap gap-x-2">
                  <span className="font-medium">{envName(envId)}</span>
                  {regs.map((r) => (
                    <span key={`${r.script_id}-${r.track}`} className="text-muted-foreground">
                      {t("hooks.script_version", {
                        name: r.script_name ?? r.script ?? "",
                        v: r.version ?? "",
                      })}
                      {r.track === "canary" && ` · ${t("hooks.has_canary")}`}
                      {row.key == null && r.key != null && ` · ${r.key}`}
                    </span>
                  ))}
                </li>
              ))}
            </ul>
          </Section>
        )}
        <Section title={t("hooks.signature")}>
          <CodeBlock label={t("hooks.signature")} text={hookSignature(f, row.background)} />
        </Section>
        <Section title={t("hooks.example")}>
          <CodeBlock label={t("hooks.example")} text={hookExample(f, row.key, row.background)} />
        </Section>
      </SheetBody>
      {writable && (
        <SheetFooter>
          <Button onClick={() => setCreating(true)}>
            <Plus aria-hidden />
            {t("hooks.new_script")}
          </Button>
        </SheetFooter>
      )}
      <NewHookScript hook={hookId} open={creating} onOpenChange={setCreating} />
    </>
  );
}

/**
 * Creates a script and opens its editor, which starts from the hook's handler (`?hook=`). `newTab` opens the editor
 * in a new tab, so a half-built form behind the dialog (an alert rule) survives; `onCreated` gets the slug.
 */
export function NewHookScript({
  hook,
  open,
  onOpenChange,
  newTab,
  onCreated,
}: {
  hook: string;
  open: boolean;
  onOpenChange: (o: boolean) => void;
  newTab?: boolean;
  onCreated?: (slug: string) => void;
}) {
  const { project } = useScope();
  const navigate = useNavigate();
  const base = useBase();
  const [name, setName] = useState("");
  const slug = name
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "");
  const create = useOpMutation<Script>("scripts.create", {
    onSuccess: (s) => {
      onOpenChange(false);
      if (s.slug) onCreated?.(s.slug);
      const href = `${base}/scripts/${s.slug}?${new URLSearchParams({ hook })}`;
      if (newTab) window.open(href, "_blank", "noopener");
      else void navigate({ href });
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate({ project_id: project.id, name, slug });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("hooks.new_script")}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("scripts.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} required autoFocus />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending} disabled={!slug}>
              {t("scripts.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
