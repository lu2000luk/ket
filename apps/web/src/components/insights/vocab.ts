// Suggestions for the builders: the project's event and property definitions, cohorts and the env's group types.
// Each list is fetched only with the permission that reads it; a failed list just leaves the input free text.
import { useOpQuery } from "@/lib/api";
import { can, type MeEnv, type MeProject } from "@/lib/session";

export interface Vocab {
  events: string[];
  props: string[];
  cohorts: { id: string; name: string }[];
  groupTypes: string[];
}

export function useVocab(project: MeProject, env: MeEnv): Vocab {
  const events = can(project, "events:read");
  const defs = useOpQuery<{ definitions: { name?: string }[] }>(
    "events.list_definitions",
    { project_id: project.id, limit: 500 },
    { enabled: events },
  );
  const props = useOpQuery<{ properties: { key?: string }[] }>(
    "events.list_properties",
    { project_id: project.id, limit: 500 },
    { enabled: events },
  );
  const cohorts = useOpQuery<{ cohorts?: { id: string; name: string }[] }>(
    "cohorts.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "cohorts:read") },
  );
  const groups = useOpQuery<{ group_types?: { name?: string }[] }>(
    "groups.list_types",
    { env_id: env.id },
    { enabled: can(project, "users:read") },
  );
  return {
    events: (defs.data?.definitions ?? []).flatMap((d) => (d.name ? [d.name] : [])),
    props: (props.data?.properties ?? []).flatMap((p) => (p.key ? [p.key] : [])),
    cohorts: cohorts.data?.cohorts ?? [],
    groupTypes: (groups.data?.group_types ?? []).flatMap((g) => (g.name ? [g.name] : [])),
  };
}
