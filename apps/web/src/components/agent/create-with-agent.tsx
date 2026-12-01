// "Create with agent" on a code editor (owner item 16): makes the editor's insert target the active one and opens
// the side panel on a new conversation with `prompt` as the composer's placeholder. The editor's context rides
// with each message (`withInsertTarget`); code blocks in the reply insert into the editor.
import { Sparkles } from "lucide-react";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { activateInsertTarget } from "@/lib/insert-target";
import { useAgent } from "./panel";

export function CreateWithAgent({
  target,
  prompt,
  className,
}: {
  /** the insert target's id */
  target: string;
  prompt: string;
  className?: string;
}) {
  const agent = useAgent();
  if (!agent) return null;
  return (
    <Button
      size="icon-sm"
      variant="ghost"
      aria-label={t("agent.create_with")}
      className={className}
      onClick={() => {
        activateInsertTarget(target);
        agent.ask({ text: "", placeholder: prompt });
      }}
    >
      <Sparkles aria-hidden />
    </Button>
  );
}
