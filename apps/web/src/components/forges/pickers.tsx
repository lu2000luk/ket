// Which repository on which forge (14 §8): the forge integrations this project sees, and a searchable list of what the
// chosen one reaches. Shared by the git source, the release source and the debug file source.
import type { Schemas } from "@ket/api";
import { Plus } from "lucide-react";
import { lazy, Suspense, useDeferredValue, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { kindLabel } from "@/components/kind-label";
import { useScope } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { isForgeKind } from "@/lib/forges";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";

// the add sheet stays out of these pages until it is asked for
const AddIntegration = lazy(() =>
  import("@/components/settings/integrations").then((m) => ({ default: m.AddIntegration })),
);

export type ForgeCapability = "git_source" | "release_source" | "artifact_source";
type Install = Schemas["Integration"];

export interface RepoRef {
  integration: string | null;
  repository: string | null;
}

/** The forge integrations this environment sees that can be a `capability`. */
export function useForges(capability: ForgeCapability) {
  const { org, project, env } = useScope();
  const allowed = can(project, "integrations:read");
  const q = useOpQuery<Schemas["IntegrationsListOutput"]>(
    "integrations.list",
    { org_id: org.id, project_id: project.id, env_id: env.id, limit: 200 },
    { enabled: allowed },
  );
  return {
    ...q,
    allowed,
    forges: (q.data?.integrations ?? []).filter(
      (i) => isForgeKind(i.kind) && i.enabled !== false && i.provides?.includes(capability),
    ),
  };
}

export function RepoFields({
  capability,
  value,
  onChange,
  disabled,
}: {
  capability: ForgeCapability;
  value: RepoRef;
  onChange: (value: RepoRef) => void;
  disabled?: boolean;
}) {
  const { org, project, env } = useScope();
  const { forges, allowed, isPending, isError, error, refetch } = useForges(capability);
  const [adding, setAdding] = useState(false);
  const add = can(project, "integrations:write") && !disabled;
  const chosen = forges.find((i) => i.id === value.integration || i.name === value.integration);
  const pick = (i: Install | undefined) =>
    onChange({
      integration: i?.id ?? null,
      repository: i?.id === value.integration ? value.repository : null,
    });
  if (allowed && isError) return <QueryError error={error} retry={() => refetch()} className="" />;
  return (
    <div className="grid gap-4 sm:grid-cols-2">
      <Field>
        <FieldLabel>{t("forge.integration")}</FieldLabel>
        {allowed && isPending ? (
          <Skeleton className="h-8 w-full" />
        ) : (
          <div className="flex w-full items-center gap-2">
            {forges.length > 0 && (
              <Picker
                label={t("forge.integration")}
                className="flex-1"
                placeholder={t("forge.choose")}
                disabled={disabled}
                options={forges.map((i) => ({
                  value: i.id ?? "",
                  label: i.name ?? "",
                  hint: kindLabel("forge", i.kind ?? ""),
                  icon: kindIcon(i.kind ?? ""),
                }))}
                value={chosen?.id ?? null}
                onChange={(id) => pick(forges.find((i) => i.id === id))}
              />
            )}
            {add &&
              (forges.length > 0 ? (
                <Button
                  type="button"
                  size="icon"
                  variant="outline"
                  aria-label={t("forge.connect")}
                  title={t("forge.connect")}
                  onClick={() => setAdding(true)}
                >
                  <Plus aria-hidden />
                </Button>
              ) : (
                <Button
                  type="button"
                  variant="outline"
                  className="w-full"
                  onClick={() => setAdding(true)}
                >
                  <Plus aria-hidden />
                  {t("forge.connect")}
                </Button>
              ))}
            {forges.length === 0 && !add && (
              <span className="text-body text-muted-foreground">{t("forge.none")}</span>
            )}
          </div>
        )}
      </Field>
      <Field>
        <FieldLabel>{t("forge.repository")}</FieldLabel>
        <RepoPicker
          // another integration: another list
          key={chosen?.id ?? ""}
          integration={chosen?.id ?? null}
          value={value.repository}
          disabled={disabled}
          onChange={(repository) => onChange({ integration: chosen?.id ?? null, repository })}
        />
      </Field>
      {adding && (
        <Suspense>
          <AddIntegration
            capability={capability}
            open
            onOpenChange={setAdding}
            place={{
              orgId: org.id,
              orgBase: `/${org.slug}/settings/integrations`,
              project,
              env,
            }}
            onCreated={(i) => {
              setAdding(false);
              void refetch();
              pick(i);
            }}
          />
        </Suspense>
      )}
    </div>
  );
}

function RepoPicker({
  integration,
  value,
  onChange,
  disabled,
}: {
  integration: string | null;
  value: string | null;
  onChange: (repository: string | null) => void;
  disabled?: boolean;
}) {
  const { org, project, env } = useScope();
  const [query, setQuery] = useState("");
  const q = useDeferredValue(query.trim());
  const at = {
    org_id: org.id,
    project_id: project.id,
    env_id: env.id,
    id: integration,
    limit: 100,
  };
  const all = useOpQuery<Out<"forges.repos">>("forges.repos", at, { enabled: !!integration });
  // the first page holds them all: no request per key
  const found = useOpQuery<Out<"forges.repos">>(
    "forges.repos",
    { ...at, q },
    { enabled: !!integration && !!all.data?.next && q !== "" },
  );
  const names = new Set(
    [...(all.data?.repos ?? []), ...(found.data?.repos ?? [])].map((r) => r.full_name ?? ""),
  );
  // a path the credentials reach but do not list (a public repository, a token without the list scope)
  const typed = /^[^\s/]+(\/[^\s/]+)+$/.test(q) && !names.has(q) ? q : null;
  if (value) names.add(value);
  if (all.isError)
    return <QueryError error={all.error} retry={() => all.refetch()} className="w-full" />;
  if (integration && all.isPending) return <Skeleton className="h-8 w-full" />;
  return (
    <Picker
      label={t("forge.repository")}
      className="w-full"
      placeholder={integration ? t("forge.choose_repo") : t("forge.choose_first")}
      searchPlaceholder={t("forge.search_repos")}
      empty={found.isFetching ? t("forge.searching") : t("forge.no_repos")}
      disabled={disabled || !integration}
      onSearch={setQuery}
      options={[
        ...[...names].filter(Boolean).map((n) => ({ value: n, label: n })),
        ...(typed ? [{ value: typed, label: typed, hint: t("forge.typed") }] : []),
      ]}
      value={value}
      onChange={onChange}
    />
  );
}
