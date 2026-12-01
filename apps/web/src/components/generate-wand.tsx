// The "Generate with AI" wand: a popover with an optional instruction. The caller runs its Op (e.g.
// `scripts.generate_test_input`, `feedback.suggest_triage`) and shows the answer as a proposal to apply or discard.
import { WandSparkles } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

export function GenerateWand({
  label,
  tooltip = t("wand.generate"),
  onGenerate,
  disabled,
  prominent,
}: {
  /** the accessible name, naming what it fills */
  label: string;
  tooltip?: string;
  /** resolves once the proposal is shown; a rejection stays in the popover */
  onGenerate: (instruction: string) => Promise<void>;
  disabled?: boolean;
  /** an outlined button the height of a default button (beside one), not a field's small ghost icon */
  prominent?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [instruction, setInstruction] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(e?: FormEvent) {
    e?.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await onGenerate(instruction.trim());
      setOpen(false);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Popover open={open} onOpenChange={(o) => !busy && setOpen(o)}>
      <PopoverTrigger
        render={
          <Button
            size={prominent ? "icon" : "icon-xs"}
            variant={prominent ? "outline" : "ghost"}
            aria-label={label}
            tooltip={tooltip}
            disabled={disabled}
          />
        }
      >
        <WandSparkles aria-hidden />
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-72">
        <form onSubmit={submit} className="flex flex-col gap-2">
          <Textarea
            aria-label={t("wand.instruction")}
            placeholder={t("wand.instruction_placeholder")}
            rows={2}
            value={instruction}
            autoFocus
            onChange={(e) => setInstruction(e.target.value)}
            onKeyDown={(e) => {
              // Enter generates, Shift+Enter is a new line
              if (e.key === "Enter" && !e.shiftKey) {
                e.preventDefault();
                void submit();
              }
            }}
          />
          {error && (
            <p role="alert" className="break-words text-destructive-foreground text-meta">
              {error}
            </p>
          )}
          <Button type="submit" size="sm" loading={busy}>
            {t("wand.run")}
          </Button>
        </form>
      </PopoverPopup>
    </Popover>
  );
}
