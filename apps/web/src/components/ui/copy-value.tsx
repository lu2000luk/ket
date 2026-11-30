// A value people paste elsewhere (ids, slugs, keys, URLs, SHAs) with a copy button that shows on hover of the value,
// its table cell or its facts row (`data-copy-row`), and on keyboard focus; always visible on touch screens.
import { Check, Copy } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

/** Writes to the clipboard; rejects where there is none, e.g. a self-host served over plain http. */
export function writeClipboard(text: string): Promise<void> {
  return navigator.clipboard
    ? navigator.clipboard.writeText(text)
    : Promise.reject(new Error("no clipboard"));
}

export function CopyValue({
  value,
  children,
  label,
  className,
  textClassName = "font-mono text-mono",
}: {
  /** what is copied */
  value: string;
  /** what is shown (default: the value) */
  children?: ReactNode;
  /** names the value for screen readers: "Copy {label}" */
  label?: string;
  className?: string;
  textClassName?: string;
}) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const id = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(id);
  }, [copied]);
  return (
    <span
      className={cn(
        "group/copy inline-flex min-w-0 max-w-full items-center gap-0.5 align-middle",
        className,
      )}
    >
      <span title={value} className={cn("min-w-0 truncate", textClassName)}>
        {children ?? value}
      </span>
      <Tip label={copied ? t("copy.copied") : t("copy.copy")} closeOnClick={false}>
        <Button
          size="icon-xs"
          variant="ghost"
          tooltip={false}
          aria-label={label ? t("copy.copy_what", { what: label }) : t("copy.copy")}
          className={cn(
            "size-5 shrink-0 text-muted-foreground opacity-0 transition-opacity focus-visible:opacity-100 group-hover/copy:opacity-100 pointer-coarse:opacity-100 [[data-copy-row]:hover_&]:opacity-100 [td:hover_&]:opacity-100",
            copied && "opacity-100",
          )}
          onClick={() =>
            void writeClipboard(value).then(
              () => setCopied(true),
              () => toast.error(new Error(t("json.copy_failed"))),
            )
          }
        >
          {copied ? <Check aria-hidden className="size-3" /> : <Copy aria-hidden className="size-3" />}
        </Button>
      </Tip>
      <span role="status" className="sr-only">
        {copied ? t("copy.copied") : ""}
      </span>
    </span>
  );
}
