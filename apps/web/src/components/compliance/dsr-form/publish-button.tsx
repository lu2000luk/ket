// The "Publish" of a page builder (data request forms, legal request pages): it publishes, or lists what stops it.
import { Link } from "@tanstack/react-router";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { NumberRoll } from "@/components/ui/number-roll";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { t } from "@/lib/i18n";
import { cn, popIn } from "@/lib/utils";

export interface PublishProblem {
  key: string;
  text: string;
  /** goes to where it is fixed in the builder */
  onFix?: () => void;
  /** the page that fixes it */
  href?: string;
}

/**
 * Publishes, or opens the list of what stops it. The count sits on the button's corner, so nothing on the page moves
 * when the preview's answer brings a problem or takes the last one away.
 */
export function PublishButton({
  problems,
  disabled,
  loading,
  label,
  onPublish,
}: {
  problems: PublishProblem[];
  disabled: boolean;
  loading: boolean;
  label: string;
  onPublish: () => void;
}) {
  const [open, setOpen] = useState(false);
  const n = problems.length;
  // the last one is fixed: a later one must not open the list by itself
  if (open && n === 0) setOpen(false);
  return (
    <Popover
      open={open}
      onOpenChange={(o) => {
        if (o && n === 0) onPublish();
        else setOpen(o);
      }}
    >
      <PopoverTrigger
        disabled={loading || (disabled && n === 0)}
        // without problems it opens nothing
        {...(n === 0 && { "aria-haspopup": undefined, "aria-expanded": undefined })}
        aria-label={
          n === 0
            ? undefined
            : `${label}, ${n === 1 ? t("dsrf.problem") : t("dsrf.problems_n", { n })}`
        }
        render={<Button loading={loading} />}
      >
        {label}
        {n > 0 && (
          <span
            className={cn(
              popIn,
              "-top-2 -right-2 absolute flex h-4 min-w-4 items-center justify-center rounded-full bg-warning-foreground px-1 text-background text-micro tabular-nums ring-2 ring-background",
            )}
          >
            <NumberRoll>{String(n)}</NumberRoll>
          </span>
        )}
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-88">
        <PopoverTitle className="mb-3 text-section">{t("dsrf.problems")}</PopoverTitle>
        <ul className="flex flex-col gap-3 text-body">
          {problems.map((p) => (
            <li key={p.key} className="flex items-start justify-between gap-3">
              <span className="min-w-0 break-words">{p.text}</span>
              {p.onFix ? (
                <Button
                  size="xs"
                  variant="outline"
                  onClick={() => {
                    setOpen(false);
                    p.onFix?.();
                  }}
                >
                  {t("dsrf.fix")}
                </Button>
              ) : (
                p.href && (
                  <Button size="xs" variant="outline" render={<Link to={p.href as "/"} />}>
                    {t("dsrf.fix")}
                  </Button>
                )
              )}
            </li>
          ))}
        </ul>
      </PopoverPopup>
    </Popover>
  );
}
