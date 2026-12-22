// A value people paste elsewhere (ids, slugs, keys, URLs, SHAs) with a copy button that shows on hover of the value,
// its table cell or its facts row (`data-copy-row`), and on keyboard focus; always visible on touch screens.
import { Check, Copy } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

/** Writes to the clipboard; rejects where there is none, e.g. a self-host served over plain http. */
export function writeClipboard(text: string): Promise<void> {
  return navigator.clipboard
    ? navigator.clipboard.writeText(text)
    : Promise.reject(new Error("no clipboard"));
}

/** Copies `text`; the icon turns into a check for a moment. "Copy {label}" to screen readers and in its tooltip. */
export function CopyButton({
  text,
  label,
  className,
}: {
  text: string;
  label?: string;
  className?: string;
}) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const id = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(id);
  }, [copied]);
  return (
    <>
      <Tip label={copied ? t("copy.copied") : t("copy.copy")} closeOnClick={false}>
        <Button
          size="icon-xs"
          variant="ghost"
          tooltip={false}
          aria-label={label ? t("copy.copy_what", { what: label }) : t("copy.copy")}
          className={cn("text-muted-foreground", className, copied && "opacity-100")}
          onClick={() =>
            void writeClipboard(text).then(
              () => setCopied(true),
              () => toast.error(new Error(t("json.copy_failed"))),
            )
          }
        >
          {copied ? <Check aria-hidden className={popIn} /> : <Copy aria-hidden />}
        </Button>
      </Tip>
      <span role="status" className="sr-only">
        {copied ? t("copy.copied") : ""}
      </span>
    </>
  );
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
      <CopyButton
        text={value}
        label={label}
        className="size-5 shrink-0 opacity-0 focus-visible:opacity-100 group-hover/copy:opacity-100 pointer-coarse:opacity-100 [&_svg:not([class*='size-'])]:size-3 [[data-copy-row]:hover_&]:opacity-100 [td:hover_&]:opacity-100"
      />
    </span>
  );
}
