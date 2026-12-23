// A pairing code (21 §8.3), large and in groups so two people can read it to each other. `hideEnd` masks the last
// group: the approving admin types it from what the other one says. Typing a code catches a mismatch far more often
// than asking "do they match?" (Kumar, Saxena et al., "Caveat Emptor", PerCom 2009; Uzun, Karvonen, Asokan, USEC 2007).
import { CopyButton } from "@/components/ui/copy-value";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export const lastGroup = (code: string) => code.slice(code.lastIndexOf("-") + 1);

/** The end of a typed code as it is shown: I and L are read as 1, O as 0 (the server's `Seal.normalize_code`). */
export const typedEnd = (typed: string) =>
  typed
    .toUpperCase()
    .replace(/[^0-9A-Z]/g, "")
    .replace(/[IL]/g, "1")
    .replace(/O/g, "0")
    .slice(-4);

export function PairingCode({
  code,
  hideEnd = false,
  className,
}: {
  code: string;
  hideEnd?: boolean;
  className?: string;
}) {
  const groups = code.split("-");
  return (
    <span className={cn("inline-flex flex-wrap items-center gap-2", className)}>
      <span
        role="img"
        aria-label={hideEnd ? t("kp.code_masked") : code.split("").join(" ")}
        className="inline-flex flex-wrap gap-1.5 font-mono font-semibold text-xl tabular-nums"
      >
        {groups.map((g, i) => (
          <span
            // biome-ignore lint/suspicious/noArrayIndexKey: the groups of one fixed code
            key={i}
            className={cn(
              "rounded-lg px-2.5 py-1",
              i === 0 ? "text-muted-foreground" : "bg-foreground/5",
            )}
          >
            {hideEnd && i === groups.length - 1 ? "•".repeat(g.length) : g}
          </span>
        ))}
      </span>
      {!hideEnd && <CopyButton text={code} label={t("kp.code")} />}
    </span>
  );
}
