// "New from template" (21 §7): the shipped dashboard templates (`dashboards.templates`) as a pick list, the picked
// one's params (a service, a page path) and an optional name; `dashboards.create_from_template` makes the dashboard.
import {
  Activity,
  Bot,
  Box,
  Code,
  Cpu,
  FileText,
  Gauge,
  HeartPulse,
  type LucideIcon,
  Network,
  ScrollText,
  Server,
  Smartphone,
  Waypoints,
} from "lucide-react";
import { type FormEvent, useState } from "react";
import { ListSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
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
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Dashboard, Tile } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export interface DashboardTemplate {
  key: string;
  name: string;
  description: string;
  category: string;
  params: { name: string; label: string; default: string }[];
  tiles: Tile[];
}

const ICONS: Record<string, LucideIcon> = {
  service_overview: Activity,
  web_performance: Gauge,
  mobile_performance: Smartphone,
  logs_overview: ScrollText,
  ket_request_traces: Network,
  ai_latency_cost: Bot,
  collector_forwarding: Waypoints,
  krm_fleet: Server,
  krm_node_overview: Server,
  krm_containers: Box,
  krm_gpus: Cpu,
  krm_checks: HeartPulse,
  krm_ket_self: Activity,
};
// the per-runtime node boards (krm_jvm, krm_nodejs, …)
const iconOf = (key: string) => ICONS[key] ?? (key.startsWith("krm_") ? Code : FileText);

export function TemplateDialog({
  open,
  projectId,
  onClose,
  onCreated,
}: {
  open: boolean;
  projectId: string;
  onClose: () => void;
  onCreated: (d: Dashboard) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-3xl">
        {open && <TemplateForm projectId={projectId} onCreated={onCreated} />}
      </DialogPopup>
    </Dialog>
  );
}

function TemplateForm({
  projectId,
  onCreated,
}: {
  projectId: string;
  onCreated: (d: Dashboard) => void;
}) {
  const q = useOpQuery<{ templates: DashboardTemplate[] }>("dashboards.templates", {
    project_id: projectId,
  });
  const templates = q.data?.templates ?? [];
  const [key, setKey] = useState<string | null>(null);
  const picked = templates.find((x) => x.key === key) ?? templates[0];
  const [values, setValues] = useState<Record<string, Record<string, string>>>({});
  const [name, setName] = useState("");
  const create = useOpMutation<Dashboard>("dashboards.create_from_template", {
    onSuccess: onCreated,
    onError: (e) => toast.error(e),
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    if (!picked) return;
    const mine = values[picked.key] ?? {};
    const params = Object.fromEntries(
      picked.params.map((p) => [p.name, (mine[p.name] ?? p.default).trim()]),
    );
    create.mutate({
      project_id: projectId,
      template: picked.key,
      ...(picked.params.length ? { params } : {}),
      ...(name.trim() ? { name: name.trim() } : {}),
    });
  }

  return (
    <form onSubmit={submit}>
      <DialogHeader>
        <DialogTitle>{t("tpl.title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="grid gap-4 sm:grid-cols-[minmax(0,1fr)_16rem]">
        {q.isError ? (
          <QueryError error={q.error} retry={() => void q.refetch()} className="m-0" />
        ) : !q.data ? (
          <ListSkeleton rows={5} />
        ) : (
          <div role="radiogroup" aria-label={t("tpl.templates")} className="flex flex-col gap-1">
            {templates.map((x) => {
              const Icon = iconOf(x.key);
              const on = picked?.key === x.key;
              return (
                // biome-ignore lint/a11y/useSemanticElements: a card-sized radio with a description
                <button
                  key={x.key}
                  type="button"
                  role="radio"
                  aria-checked={on}
                  onClick={() => setKey(x.key)}
                  className={cn(
                    "flex min-w-0 items-start gap-3 rounded-lg border border-transparent px-3 py-2.5 text-start outline-none transition-colors hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring",
                    on && "border-border bg-accent",
                  )}
                >
                  <span className="flex size-8 shrink-0 items-center justify-center rounded-md bg-muted text-muted-foreground">
                    <Icon aria-hidden className="size-4" />
                  </span>
                  <span className="flex min-w-0 flex-col gap-0.5">
                    <span className="truncate font-medium text-sm">{x.name}</span>
                    <span className="line-clamp-2 text-meta text-muted-foreground">
                      {x.description}
                    </span>
                  </span>
                  <span className="ms-auto shrink-0 pt-0.5 text-meta text-muted-foreground tabular-nums">
                    {t("dash.n_tiles", { n: x.tiles.length })}
                  </span>
                </button>
              );
            })}
          </div>
        )}
        <div className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("tpl.name")}</FieldLabel>
            <Input
              value={name}
              onChange={(e) => setName(e.target.value)}
              placeholder={picked?.name}
              maxLength={200}
            />
          </Field>
          {picked?.params.map((p) => (
            <Field key={`${picked.key}.${p.name}`}>
              <FieldLabel>{p.label}</FieldLabel>
              <Input
                value={values[picked.key]?.[p.name] ?? p.default}
                onChange={(e) =>
                  setValues((v) => ({
                    ...v,
                    [picked.key]: { ...v[picked.key], [p.name]: e.target.value },
                  }))
                }
                placeholder={t("dash.param_any")}
                maxLength={1024}
              />
            </Field>
          ))}
        </div>
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button type="submit" loading={create.isPending} disabled={!picked}>
          {t("tpl.create")}
        </Button>
      </DialogFooter>
    </form>
  );
}
