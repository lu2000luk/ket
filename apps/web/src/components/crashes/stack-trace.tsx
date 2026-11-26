// <StackTrace> (08 §11 crash plan, DESIGN.md "Code and logs"): one stack, crashing frame first, mono 12 with line
// numbers. App frames read at full contrast, library frames are dimmed and can be hidden when the stack has app
// frames; the first app frame with source context starts open. Symbolicated frames are marked, with the original
// (minified / native) location in the mark's title.
import { useId, useState } from "react";
import {
  Accordion,
  AccordionItem,
  AccordionPanel,
  AccordionTrigger,
} from "@/components/ui/accordion";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import {
  type Frame,
  frameFunction,
  frameLocation,
  framesNewestFirst,
  type Stacktrace,
} from "@/lib/crashes";
import { formatNumber, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function StackTrace({
  stack,
  label,
}: {
  stack: Stacktrace | null | undefined;
  label: string;
}) {
  const frames = framesNewestFirst(stack);
  const hasApp = frames.some((f) => f.in_app);
  const [appOnly, setAppOnly] = useState(hasApp);
  const id = useId();
  // keyed by position in the full stack so toggling the filter keeps the same frames open
  const indexed = frames.map((f, i) => ({ f, key: String(i) }));
  const firstOpen = indexed.find(({ f }) => f.in_app && f.context_line != null)?.key;
  const [open, setOpen] = useState<string[]>(firstOpen ? [firstOpen] : []);
  if (frames.length === 0)
    return <p className="text-body text-muted-foreground">{t("crashes.no_frames")}</p>;
  const shown = appOnly ? indexed.filter(({ f }) => f.in_app) : indexed;
  const hidden = frames.length - shown.length;
  return (
    <section className="flex min-w-0 flex-col gap-2" aria-label={label}>
      <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground">
        <span className="tabular-nums">
          {t(frames.length === 1 ? "crashes.frames_count_one" : "crashes.frames_count", {
            n: formatNumber(frames.length),
          })}
        </span>
        {appOnly && hidden > 0 && (
          <span className="tabular-nums">
            {t(hidden === 1 ? "crashes.frames_hidden_one" : "crashes.frames_hidden", {
              n: formatNumber(hidden),
            })}
          </span>
        )}
        {hasApp && (
          <Label
            htmlFor={id}
            className="ms-auto flex items-center gap-2 font-normal text-meta text-muted-foreground"
          >
            <Switch id={id} checked={appOnly} onCheckedChange={setAppOnly} />
            {t("crashes.frames_app_only")}
          </Label>
        )}
      </div>
      <Accordion
        multiple
        value={open}
        onValueChange={(v) => setOpen(v as string[])}
        className="overflow-hidden rounded-xl border bg-card"
      >
        {shown.map(({ f, key }) => (
          // frames have no id; position in the stack is stable for one payload
          <FrameRow key={key} frame={f} value={key} />
        ))}
      </Accordion>
    </section>
  );
}

function Mark({ children, title }: { children: string; title?: string }) {
  return (
    <span
      title={title}
      className="inline-flex h-4 shrink-0 items-center rounded-sm border px-1 font-sans text-[11px] text-muted-foreground leading-none"
    >
      {children}
    </span>
  );
}

function FrameRow({ frame: f, value }: { frame: Frame; value: string }) {
  const hasContext = f.context_line != null;
  const head = (
    <span
      className={cn(
        "flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 text-start text-mono",
        !f.in_app && "text-muted-foreground",
      )}
    >
      <span className={cn("break-all", f.in_app && "font-semibold text-foreground")}>
        {frameFunction(f)}
      </span>
      <span className="min-w-0 truncate text-muted-foreground" title={frameLocation(f)}>
        {frameLocation(f)}
      </span>
      {f.in_app && <Mark>{t("crashes.in_app")}</Mark>}
      {f.symbolicated && (
        <Mark title={f.raw ? t("crashes.frame_raw", { at: frameLocation(f.raw) }) : undefined}>
          {t("crashes.symbolicated")}
        </Mark>
      )}
      {f.inlined && <Mark>{t("crashes.inlined")}</Mark>}
    </span>
  );
  if (!hasContext)
    return (
      <div className={cn("flex border-b px-3 py-2 last:border-b-0", !f.in_app && "bg-muted/40")}>
        {head}
      </div>
    );
  const first = (f.lineno ?? 0) - (f.pre_context?.length ?? 0);
  const lines = [...(f.pre_context ?? []), f.context_line ?? "", ...(f.post_context ?? [])];
  const at = f.pre_context?.length ?? 0;
  return (
    <AccordionItem value={value} className={cn(!f.in_app && "bg-muted/40")}>
      <AccordionTrigger className="items-center rounded-none px-3 py-2 hover:bg-muted">
        {head}
      </AccordionTrigger>
      <AccordionPanel className="pb-0">
        <pre className="overflow-x-auto border-t bg-muted/60 py-1.5 text-foreground text-mono">
          {lines.map((l, i) => (
            <div
              // biome-ignore lint/suspicious/noArrayIndexKey: source lines are positional
              key={i}
              className={cn(
                "pe-3",
                i === at && "bg-destructive/10 shadow-[inset_2px_0_0_var(--color-destructive)]",
              )}
            >
              {i === at && <span className="sr-only">{t("crashes.crashing_line")} </span>}
              <span className="inline-block w-12 select-none pe-3 text-end text-muted-foreground tabular-nums">
                {f.lineno != null ? first + i : ""}
              </span>
              {l}
            </div>
          ))}
        </pre>
      </AccordionPanel>
    </AccordionItem>
  );
}
