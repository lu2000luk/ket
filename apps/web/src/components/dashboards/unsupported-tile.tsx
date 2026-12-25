// A tile of an imported Grafana panel whose query Ket cannot run (26 §19.2): why, the query as it was, and the way
// to fix it. An export gives the original panel back.
import { Pencil } from "lucide-react";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { t } from "@/lib/i18n";
import { LANG_LABEL, type Lang } from "./obs-tile";

export function UnsupportedTileBody({
  config,
  onEdit,
}: {
  config: Record<string, unknown> | undefined;
  onEdit?: () => void;
}) {
  const c = (config ?? {}) as { reason?: string; language?: Lang; query?: string };
  return (
    <div className="flex h-full min-h-0 flex-col gap-2">
      <p className="shrink-0 text-meta text-muted-foreground">
        {c.reason ?? t("gjson.unsupported")}
      </p>
      {c.query && (
        <CodeBlock
          label={(c.language && LANG_LABEL[c.language]) ?? t("gjson.query")}
          text={c.query}
          className="whitespace-pre-wrap break-words"
        />
      )}
      {onEdit && c.query && (
        <Button variant="outline" size="sm" className="shrink-0 self-start" onClick={onEdit}>
          <Pencil aria-hidden />
          {t("gjson.edit_query")}
        </Button>
      )}
    </div>
  );
}
