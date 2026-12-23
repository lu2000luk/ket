// Read-only code or text to paste elsewhere: keyboard-scrollable, copied by its button or its context menu (selected
// text keeps the browser's own menu).
import { ContextMenu, copyAction } from "@/components/ui/action-menu";
import { CopyButton } from "@/components/ui/copy-value";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function CodeBlock({
  label,
  text,
  className,
  copyButton = true,
}: {
  label: string;
  text: string;
  className?: string;
  /** false where a labelled copy button already sits next to the block */
  copyButton?: boolean;
}) {
  return (
    <figure aria-label={label} className="relative min-w-0">
      <ContextMenu
        actions={[copyAction("copy", t("copy.copy_what", { what: label }), text)]}
        className={cn(
          "max-h-96 overflow-auto rounded-lg border bg-muted/50 p-3 font-mono text-mono",
          copyButton && "pe-10",
          className,
        )}
        // a scrollable region must be reachable by keyboard
        tabIndex={0}
        render={<pre />}
      >
        {text}
      </ContextMenu>
      {/* opaque: a long line scrolls under it */}
      {copyButton && (
        <CopyButton text={text} label={label} className="absolute end-2 top-2 bg-muted" />
      )}
    </figure>
  );
}
