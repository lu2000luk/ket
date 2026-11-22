import { useParams } from "@tanstack/react-router";
import { useOpQuery } from "@/lib/api";
import type { Script } from "@/lib/scripts";
import { useScope } from "./parts";

/** The script of the current `/scripts/$scriptId` route (`scripts.get`, cached for every sub-page). */
export function useScript() {
  const { project } = useScope();
  const { scriptId } = useParams({ from: "/$org/$project/$env/scripts/$scriptId" });
  return useOpQuery<Script>("scripts.get", { project_id: project.id, id: scriptId });
}
