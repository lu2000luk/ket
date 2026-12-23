// `/settings/annotations` (22 §19, §22): which automatic annotations show and in which environments, and how long they
// are kept.
import { createFileRoute } from "@tanstack/react-router";
import { RotateCcw } from "lucide-react";
import { Section, SettingsForm, SettingsPage, useSave } from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { AUTO_KINDS, kindIcon, kindLabelKey } from "@/lib/annotations";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/annotations")({
  head: () => ({ meta: [{ title: `${t("nav.annotations")} · Ket` }] }),
  component: AnnotationSettingsPage,
});

type Kind = (typeof AUTO_KINDS)[number];
interface KindSetting {
  enabled: boolean;
  /** the environments chosen; null: the kind's default */
  envs: string[] | null;
  /** the environments it shows in now; null: all of them */
  applies_to: string[] | null;
  default: boolean;
}
interface Settings {
  kinds: Record<Kind, KindSetting>;
  retention_days: number;
}
type Change = {
  project_id: string;
  kinds: Partial<Record<Kind, { enabled?: boolean; envs?: string[] | null } | null>>;
};

function AnnotationSettingsPage() {
  const { project } = Route.useRouteContext();
  const input = { project_id: project.id };
  const q = useOpQuery<Settings>("annotations.settings_get", input, {
    enabled: can(project, "insights:read"),
  });
  const editable = can(project, "insights:admin");
  const change = useOpMutation<Settings, Change>("annotations.settings_update", {
    onError: (e) => toast.error(e),
  });
  const retention = useSave<Settings>("annotations.settings_update");
  if (!can(project, "insights:read")) return <NoAccess />;
  // optimistic: a switch shows its new value while the save runs, the old one again when it fails
  const pending = change.isPending ? change.variables.kinds : {};
  const setKind = (k: Kind, v: Change["kinds"][Kind]) =>
    change.mutate({ ...input, kinds: { [k]: v } });
  const envs = project.environments;
  const names = (ids: string[] | null) =>
    ids === null
      ? t("ann.set.all_envs")
      : envs
          .filter((e) => ids.includes(e.id))
          .map((e) => e.name)
          .join(", ") || "—";
  return (
    <SettingsPage title={t("nav.annotations")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <>
          <Section title={t("ann.set.kinds")} variant="flush" wide>
            <ul className="divide-y">
              {AUTO_KINDS.map((k) => {
                const Icon = kindIcon(k);
                const name = t(kindLabelKey(k));
                const s = q.data?.kinds[k];
                const next = pending[k];
                const on = next?.enabled ?? s?.enabled ?? false;
                return (
                  <li
                    key={k}
                    className="flex min-h-12 flex-wrap items-center gap-x-4 gap-y-2 px-4 py-2"
                  >
                    <span className="flex min-w-40 flex-1 items-center gap-2 text-body">
                      <Icon aria-hidden className="size-4 text-muted-foreground" />
                      {name}
                    </span>
                    {s ? (
                      <>
                        <Button
                          size="icon-sm"
                          variant="ghost"
                          aria-label={t("ann.set.reset")}
                          // the place stays: nothing moves when a kind gets its first override
                          className={s.default ? "invisible" : undefined}
                          disabled={!editable || change.isPending}
                          onClick={() => setKind(k, null)}
                        >
                          <RotateCcw aria-hidden />
                        </Button>
                        <Picker
                          multiple
                          size="sm"
                          label={t("ann.set.envs_of", { kind: name })}
                          placeholder={t("ann.set.default_envs", { envs: names(s.applies_to) })}
                          className="w-56 sm:w-64"
                          disabled={!editable || !on}
                          options={envs.map((e) => ({ value: e.id, label: e.name }))}
                          value={next?.envs ?? s.envs ?? []}
                          onChange={(v) => setKind(k, { envs: v.length ? v : null })}
                        />
                        <Switch
                          aria-label={t("ann.set.enable", { kind: name })}
                          checked={on}
                          disabled={!editable}
                          onCheckedChange={(enabled) => setKind(k, { enabled })}
                        />
                      </>
                    ) : (
                      // the reset button's place, the picker and the switch: they wrap like them on a narrow page
                      <>
                        <span className="size-7" />
                        <Skeleton className="h-7 w-56 sm:w-64" />
                        <Skeleton className="h-5 w-9.5 sm:w-7.5" />
                      </>
                    )}
                  </li>
                );
              })}
            </ul>
          </Section>
          <Section title={t("ann.set.retention")} variant="flush">
            <SettingsForm
              key={q.data?.retention_days}
              value={{ retention_days: q.data?.retention_days }}
              fields={[
                {
                  name: "retention_days",
                  label: t("ann.set.retention_days"),
                  kind: "number",
                  required: true,
                  min: 30,
                  max: 3650,
                  step: 1,
                  help: t("ann.set.retention_help"),
                },
              ]}
              disabled={!editable || !q.data}
              pending={retention.isPending}
              onSave={(c) => retention.mutate({ ...input, ...c })}
            />
          </Section>
        </>
      )}
    </SettingsPage>
  );
}
