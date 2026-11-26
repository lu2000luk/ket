// /scripts (08 §2.5): scripts list with the active deployment per env, hook registry summary, new script, and the
// script settings of this env (ctx capture rate) and project (network egress).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { EnvLink, Page, PageHeader, StatusBadge, useBase, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { bpToPercent, type Deployment, type Out, type Script } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/")({ component: ScriptsPage });

function ScriptsPage() {
  const { project, env } = Route.useRouteContext();
  const scripts = useOpQuery<Out<"scripts.list">>("scripts.list", {
    project_id: project.id,
    limit: 200,
  });
  const deployments = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    status: "active",
    limit: 200,
  });
  const canary = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    status: "active",
    track: "canary",
    limit: 200,
  });
  const [creating, setCreating] = useState(false);
  const live = new Map((deployments.data?.deployments ?? []).map((d) => [d.script_id, d]));
  const canaries = new Map((canary.data?.deployments ?? []).map((d) => [d.script_id, d]));

  return (
    <Page>
      <PageHeader
        title={t("scripts.title")}
        actions={
          can(project, "scripts:write") && (
            <Button onClick={() => setCreating(true)}>
              <Plus aria-hidden />
              {t("scripts.new")}
            </Button>
          )
        }
      />
      {scripts.isError ? (
        <QueryError error={scripts.error} retry={() => scripts.refetch()} />
      ) : scripts.isPending ? (
        <Skeleton className="h-40 w-full" />
      ) : (scripts.data.scripts ?? []).length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("scripts.empty")}</p>
      ) : (
        <Table aria-label={t("scripts.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("scripts.name")}</TableHead>
              <TableHead>{t("scripts.runtime")}</TableHead>
              <TableHead>{t("scripts.origin")}</TableHead>
              <TableHead>{t("scripts.live_in", { env: env.name })}</TableHead>
              <TableHead>{t("scripts.updated")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(scripts.data.scripts ?? []).map((s) => (
              <ScriptRow
                key={s.id}
                script={s}
                stable={live.get(s.id)}
                canary={canaries.get(s.id)}
              />
            ))}
          </TableBody>
        </Table>
      )}
      <Hooks envId={env.id} />
      <Settings />
      <NewScript open={creating} onOpenChange={setCreating} />
    </Page>
  );
}

function ScriptRow({
  script,
  stable,
  canary,
}: {
  script: Script;
  stable?: Deployment;
  canary?: Deployment;
}) {
  return (
    <TableRow>
      <TableCell>
        <EnvLink to={`/scripts/${script.slug ?? script.id}`}>{script.name}</EnvLink>
        <div className="font-mono text-muted-foreground text-xs">{script.slug}</div>
      </TableCell>
      <TableCell>{script.runtime}</TableCell>
      <TableCell>{script.origin}</TableCell>
      <TableCell>
        {stable ? (
          <span className="flex items-center gap-2">
            <StatusBadge status={stable.status} />
            <code className="text-xs">{stable.version_id}</code>
            {canary && (
              <span className="text-info-foreground text-xs">
                {t("scripts.canary_at", { percent: bpToPercent(canary.rollout_bp) })}
              </span>
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">{t("scripts.not_deployed")}</span>
        )}
      </TableCell>
      <TableCell>
        <When at={script.updated_at} />
      </TableCell>
    </TableRow>
  );
}

interface HookRow {
  hook: string;
  family?: string;
  variant?: string;
  handlers?: { script?: string; priority?: number; stable?: unknown; canary?: unknown }[];
}

function Hooks({ envId }: { envId: string }) {
  const q = useOpQuery<{ version?: number; hooks?: HookRow[] }>("script_handlers.list", {
    env_id: envId,
  });
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("scripts.hooks")}</CardTitle>
      </CardHeader>
      <CardPanel>
        {q.isError ? (
          <QueryError error={q.error} />
        ) : q.isPending ? (
          <Skeleton className="h-16 w-full" />
        ) : (q.data.hooks ?? []).length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("scripts.no_hooks")}</p>
        ) : (
          <ul className="flex flex-wrap gap-2">
            {(q.data.hooks ?? []).map((h) => (
              <li key={h.hook} className="rounded-md border px-2 py-1 font-mono text-xs">
                {h.hook}{" "}
                <span className="text-muted-foreground">
                  ({(h.handlers ?? []).map((x) => x.script).join(", ")})
                </span>
              </li>
            ))}
          </ul>
        )}
      </CardPanel>
    </Card>
  );
}

function Settings() {
  const { project, env } = Route.useRouteContext();
  const settings = useOpQuery<Out<"script_settings.get">>("script_settings.get", {
    env_id: env.id,
  });
  const egress = useOpQuery<Out<"script_egress.get">>("script_egress.get", {
    project_id: project.id,
  });
  const saveRate = useOpMutation("script_settings.update", {
    onSuccess: () => toast.success(t("scripts.settings_saved")),
    onError: (e) => toast.error(e),
  });
  const saveEgress = useOpMutation("script_egress.update", {
    onSuccess: () => toast.success(t("scripts.settings_saved")),
    onError: (e) => toast.error(e),
  });
  const [rate, setRate] = useState<string | null>(null);
  const [allow, setAllow] = useState<string | null>(null);
  const [deny, setDeny] = useState<string | null>(null);
  const writable = can(project, "scripts:write");
  const lines = (s: string) =>
    s
      .split("\n")
      .map((x) => x.trim())
      .filter(Boolean);

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("scripts.settings")}</CardTitle>
      </CardHeader>
      <CardPanel className="grid grid-cols-1 gap-6 md:grid-cols-2">
        <form
          className="flex flex-col gap-3"
          onSubmit={(e: FormEvent) => {
            e.preventDefault();
            const v = (rate ?? "").trim();
            saveRate.mutate({ env_id: env.id, capture_ok_rate: v === "" ? null : Number(v) });
          }}
        >
          <Field>
            <FieldLabel>{t("scripts.capture_rate")}</FieldLabel>
            <Input
              type="number"
              min={0}
              max={1}
              step={0.001}
              value={rate ?? String(settings.data?.capture_ok_rate ?? "")}
              onChange={(e) => setRate(e.target.value)}
              disabled={!writable}
            />
            <FieldDescription>{t("scripts.capture_rate_body")}</FieldDescription>
          </Field>
          {writable && (
            <div>
              <Button type="submit" size="sm" loading={saveRate.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
        <form
          className="flex flex-col gap-3"
          onSubmit={(e: FormEvent) => {
            e.preventDefault();
            saveEgress.mutate({
              project_id: project.id,
              ...(allow !== null ? { allow_hosts: lines(allow) } : {}),
              ...(deny !== null ? { deny_hosts: lines(deny) } : {}),
            });
          }}
        >
          <Field className="w-full">
            <FieldLabel>{t("scripts.allow_hosts")}</FieldLabel>
            <Textarea
              rows={3}
              className="font-mono text-xs"
              value={allow ?? (egress.data?.allow_hosts ?? []).join("\n")}
              onChange={(e) => setAllow(e.target.value)}
              disabled={!writable}
            />
          </Field>
          <Field className="w-full">
            <FieldLabel>{t("scripts.deny_hosts")}</FieldLabel>
            <Textarea
              rows={3}
              className="font-mono text-xs"
              value={deny ?? (egress.data?.deny_hosts ?? []).join("\n")}
              onChange={(e) => setDeny(e.target.value)}
              disabled={!writable}
            />
            <FieldDescription>{t("scripts.hosts_body")}</FieldDescription>
          </Field>
          <div className="flex items-center gap-2 text-sm">
            <Switch
              checked={!!egress.data?.block_private_network}
              disabled={!writable || egress.isPending}
              onCheckedChange={(v) =>
                saveEgress.mutate({ project_id: project.id, block_private_network: v })
              }
              aria-label={t("scripts.block_private")}
            />
            {t("scripts.block_private")}
          </div>
          {writable && (
            <div>
              <Button type="submit" size="sm" loading={saveEgress.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
      </CardPanel>
      {settings.isError && <QueryError error={settings.error} />}
    </Card>
  );
}

function NewScript({ open, onOpenChange }: { open: boolean; onOpenChange: (o: boolean) => void }) {
  const { project } = Route.useRouteContext();
  const navigate = useNavigate();
  const base = useBase();
  const [name, setName] = useState("");
  const [slug, setSlug] = useState("");
  const [description, setDescription] = useState("");
  const create = useOpMutation<Script>("scripts.create", {
    onSuccess: (s) => {
      onOpenChange(false);
      void navigate({ href: `${base}/scripts/${s.slug}` });
    },
    onError: (e) => toast.error(e),
  });
  const autoSlug = name
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "");

  function submit(e: FormEvent) {
    e.preventDefault();
    create.mutate({
      project_id: project.id,
      name,
      slug: slug || autoSlug,
      ...(description ? { description } : {}),
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("scripts.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("scripts.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} required />
              {slug === "" && autoSlug !== "" && (
                <FieldDescription className="font-mono">{autoSlug}</FieldDescription>
              )}
            </Field>
            <OptionalFields>
              <OptionalField label={t("scripts.slug")}>
                <Field>
                  <FieldLabel>{t("scripts.slug")}</FieldLabel>
                  <Input
                    value={slug}
                    placeholder={autoSlug}
                    onChange={(e) => setSlug(e.target.value)}
                    pattern="[a-z0-9_-]+"
                  />
                  <FieldDescription>{t("scripts.slug_body")}</FieldDescription>
                </Field>
              </OptionalField>
              <OptionalField label={t("scripts.description_label")}>
                <Field>
                  <FieldLabel>{t("scripts.description_label")}</FieldLabel>
                  <Input value={description} onChange={(e) => setDescription(e.target.value)} />
                </Field>
              </OptionalField>
            </OptionalFields>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("scripts.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
