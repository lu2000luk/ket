// `/events/definitions/$name` (08 §2.5, 02 §13): one event's definition as an entity page: the latest events of the
// name in the main column; the sidebar holds the facts (volume, first and last seen), the definition form
// (description, tags, verified = the edge's `strict_schema` accepts it, hidden = out of pickers) and the expected
// and required properties, and who may send it (sender types, allowlist, property schema, rate limit, rejections).
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowUpRight } from "lucide-react";
import { type FormEvent, useState } from "react";
import { EventTable } from "@/components/data/event-table";
import { SendPermissions } from "@/components/data/send-permissions";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { DetailLayout, Facts, Page, PageHeader, Section, SidePanel } from "@/components/page";
import {
  Delayed,
  EmptyState,
  NoAccess,
  PageSkeleton,
  QueryError,
  TableSkeleton,
} from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { EventDefinition, EventRow } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/events/definitions/$name")({
  component: Definition,
});

interface DefinitionOut {
  definition: EventDefinition;
  expected_properties?: string[];
  required_properties?: string[];
}

function Definition() {
  const { org, project, env } = Route.useRouteContext();
  const { name } = Route.useParams();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const q = useOpQuery<DefinitionOut>(
    "events.get_definition",
    { project_id: project.id, name },
    { enabled: can(project, "events:read") },
  );
  const recent = useOpQuery<{ events: EventRow[] }>(
    "events.list",
    { env_id: env.id, events: [name], limit: 20 },
    { enabled: can(project, "events:read"), staleTime: 0 },
  );
  const setIcon = useOpMutation<{ definition: EventDefinition }>("events.update_definition");
  if (!can(project, "events:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <PageSkeleton />;
  const d = q.data.definition;
  const expected = q.data.expected_properties ?? [];
  const required = new Set(q.data.required_properties ?? []);

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("defs.title"), href: `${base}/events/definitions` },
          { label: name, icon: d.icon, kind: "event" },
        ]}
        icon={
          <EntityIconButton
            icon={d.icon}
            kind="event"
            disabled={!can(project, "events:write")}
            onChange={(icon) =>
              setIcon.mutateAsync({ project_id: project.id, name, icon }).then((o) => o.definition)
            }
          />
        }
        title={<span className="font-mono">{name}</span>}
        description={d.description || undefined}
        meta={
          <>
            {d.verified && <StatusBadge tone="success" label={t("defs.verified")} />}
            {d.builtin && <StatusBadge tone="neutral" label={t("defs.builtin")} />}
            {d.hidden && <StatusBadge tone="neutral" label={t("defs.hidden")} />}
            <span className="tabular-nums">
              {t("def.volume", { n: formatNumber(d.volume_30d ?? 0) })}
            </span>
            {d.last_seen && (
              <span>
                {t("defs.last_seen")} <Ago iso={d.last_seen} className="text-foreground" />
              </span>
            )}
          </>
        }
        actions={
          <Button variant="outline" render={<Link to={`${base}/events/explore` as "/"} />}>
            {t("def.explore")}
            <ArrowUpRight aria-hidden />
          </Button>
        }
      />
      <DetailLayout
        aside={
          <>
            <SidePanel title={t("def.facts")}>
              <Facts
                items={[
                  [
                    t("defs.volume_events"),
                    <span key="v" className="tabular-nums">
                      {formatNumber(d.volume_30d ?? 0)}
                    </span>,
                  ],
                  [t("def.first_seen"), d.first_seen && formatDateTime(d.first_seen)],
                  [t("defs.last_seen"), d.last_seen && formatDateTime(d.last_seen)],
                ]}
              />
            </SidePanel>
            <DefinitionForm
              key={JSON.stringify(d)}
              projectId={project.id}
              def={d}
              canWrite={can(project, "events:write")}
            />
            <SendPermissions
              projectId={project.id}
              envId={env.id}
              name={name}
              canWrite={can(project, "events:write")}
            />
            <SidePanel title={t("def.properties")}>
              {expected.length === 0 ? (
                <p className="text-meta text-muted-foreground">{t("def.no_properties")}</p>
              ) : (
                <ul aria-label={t("def.properties")} className="flex flex-col divide-y">
                  {expected.map((p) => (
                    <li key={p} className="flex items-center justify-between gap-2 py-1.5">
                      <span className="truncate font-mono text-mono">{p}</span>
                      {required.has(p) && <StatusBadge tone="info" label={t("def.required")} />}
                    </li>
                  ))}
                </ul>
              )}
            </SidePanel>
          </>
        }
      >
        <Section title={t("def.recent")} description={t("def.recent_body")}>
          {recent.isPending ? (
            <Delayed>
              <TableSkeleton rows={6} />
            </Delayed>
          ) : recent.isError ? (
            <QueryError error={recent.error} retry={() => recent.refetch()} className="" />
          ) : recent.data.events.length === 0 ? (
            <EmptyState title={t("def.no_recent")} description={t("def.no_recent_body")} />
          ) : (
            <EventTable rows={recent.data.events} label={t("def.recent")} base={base} />
          )}
        </Section>
      </DetailLayout>
    </Page>
  );
}

function DefinitionForm({
  projectId,
  def,
  canWrite,
}: {
  projectId: string;
  def: EventDefinition;
  canWrite: boolean;
}) {
  const [verified, setVerified] = useState(!!def.verified);
  const [hidden, setHidden] = useState(!!def.hidden);
  const [error, setError] = useState<string | null>(null);
  const save = useOpMutation("events.update_definition", {
    onSuccess: () => toast.success(t("def.saved")),
    onError: (e) => setError(errorMessage(e)),
  });

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    setError(null);
    save.mutate({
      project_id: projectId,
      name: def.name,
      description: String(f.get("description") ?? ""),
      tags: String(f.get("tags") ?? "")
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean),
      verified,
      hidden,
    });
  }

  return (
    <SidePanel title={t("def.definition")}>
      <form className="flex flex-col gap-4" onSubmit={submit}>
        <fieldset disabled={!canWrite} className="flex flex-col gap-4">
          <Field>
            <FieldLabel>
              {t("defs.description")}{" "}
              <span className="font-normal text-muted-foreground">{t("form.optional")}</span>
            </FieldLabel>
            <Textarea name="description" rows={3} defaultValue={def.description ?? ""} />
          </Field>
          <Label className="flex items-start gap-2 font-normal text-body">
            <Switch
              checked={verified}
              onCheckedChange={setVerified}
              aria-label={t("defs.verified")}
            />
            <span className="text-muted-foreground">{t("def.verified_help")}</span>
          </Label>
          <OptionalFields>
            <OptionalField label={t("defs.tags")} set={(def.tags ?? []).length > 0}>
              <Field>
                <FieldLabel>{t("defs.tags")}</FieldLabel>
                <Input name="tags" defaultValue={(def.tags ?? []).join(", ")} />
                <FieldDescription>{t("def.tags_help")}</FieldDescription>
              </Field>
            </OptionalField>
            <OptionalField
              label={t("def.hidden")}
              set={!!def.hidden}
              onOpen={() => setHidden(true)}
            >
              <Label className="flex items-start gap-2 font-normal text-body">
                <Switch
                  checked={hidden}
                  onCheckedChange={setHidden}
                  aria-label={t("defs.hidden")}
                />
                <span className="text-muted-foreground">{t("def.hidden_help")}</span>
              </Label>
            </OptionalField>
          </OptionalFields>
        </fieldset>
        {error && (
          <p role="alert" className="text-body text-destructive-foreground">
            {error}
          </p>
        )}
        {canWrite && (
          <div>
            <Button type="submit" size="sm" loading={save.isPending}>
              {t("common.save")}
            </Button>
          </div>
        )}
      </form>
    </SidePanel>
  );
}
