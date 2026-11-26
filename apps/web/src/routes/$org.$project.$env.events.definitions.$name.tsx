// `/events/definitions/$name` (08 §2.5, 02 §13): one event's definition: description, tags, verified (the edge's
// `strict_schema` accepts it) and hidden (out of pickers), expected and required properties, and its latest events.
import { createFileRoute, Link } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { EventTable } from "@/components/data/event-table";
import { PageHeader } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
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
  if (!can(project, "events:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={<span className="font-mono">{name}</span>}
        description={
          q.data ? (
            t("def.summary", {
              volume: formatNumber(q.data.definition.volume_30d ?? 0),
              seen: q.data.definition.last_seen ? formatDateTime(q.data.definition.last_seen) : "—",
            })
          ) : (
            <Skeleton className="h-4 w-64" />
          )
        }
        actions={
          <Button variant="outline" render={<Link to={`${base}/events/explore` as "/"} />}>
            {t("def.explore")}
          </Button>
        }
      />
      {q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : (
        <div className="grid gap-6 lg:grid-cols-2">
          <DefinitionForm
            key={JSON.stringify(q.data.definition)}
            projectId={project.id}
            def={q.data.definition}
            canWrite={can(project, "events:write")}
          />
          <Card>
            <CardHeader>
              <CardTitle>{t("def.properties")}</CardTitle>
            </CardHeader>
            <CardPanel className="flex flex-wrap gap-1">
              {(q.data.expected_properties ?? []).length === 0 ? (
                <p className="text-muted-foreground text-sm">{t("data.none")}</p>
              ) : (
                (q.data.expected_properties ?? []).map((p) => (
                  <Badge
                    key={p}
                    variant={q.data.required_properties?.includes(p) ? "default" : "outline"}
                  >
                    {p}
                    {q.data.required_properties?.includes(p) && ` · ${t("def.required")}`}
                  </Badge>
                ))
              )}
            </CardPanel>
          </Card>
        </div>
      )}
      <section className="flex flex-col gap-2">
        <h2 className="font-semibold text-lg">{t("def.recent")}</h2>
        {recent.isPending ? (
          <Skeleton className="h-32 w-full" />
        ) : recent.isError ? (
          <QueryError error={recent.error} retry={() => recent.refetch()} />
        ) : recent.data.events.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("explore.empty")}</p>
        ) : (
          <EventTable rows={recent.data.events} label={t("def.recent")} base={base} />
        )}
      </section>
    </div>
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
    <Card>
      <CardHeader>
        <CardTitle>{t("def.definition")}</CardTitle>
      </CardHeader>
      <CardPanel>
        <form className="flex flex-col gap-4" onSubmit={submit}>
          <fieldset disabled={!canWrite} className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("defs.description")}</FieldLabel>
              <Textarea name="description" rows={2} defaultValue={def.description ?? ""} />
            </Field>
            <div className="flex items-center gap-2 text-sm">
              <Switch
                checked={verified}
                onCheckedChange={setVerified}
                aria-label={t("defs.verified")}
              />
              {t("def.verified_help")}
            </div>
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
                <div className="flex items-center gap-2 text-sm">
                  <Switch
                    checked={hidden}
                    onCheckedChange={setHidden}
                    aria-label={t("defs.hidden")}
                  />
                  {t("def.hidden_help")}
                </div>
              </OptionalField>
            </OptionalFields>
          </fieldset>
          {error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {error}
            </p>
          )}
          {canWrite && (
            <div>
              <Button type="submit" loading={save.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
      </CardPanel>
    </Card>
  );
}
